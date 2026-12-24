import SwiftUI
import WalrusCore

/// Sheet for adding a project located on a remote SSH device: pick or add a device, browse
/// its folders over SSH, then resolve and add the chosen folder.
struct AddRemoteProjectSheet: View {
  /// Pre-populated state for offscreen snapshots; prevents any live SSH connection.
  struct PreviewState {
    var deviceID: UUID?
    var path: String = "~"
    var folder: RemoteFolder?
    var error: String?
    var unknownHostKey: RemoteHostKey?
    var addingDevice: Bool = false
    var editorCheckState: DeviceCheckState?
  }

  private enum PendingHostAction {
    case browse(String)
    case add(String)
  }

  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  var preview: PreviewState?

  @State private var selectedDeviceID: UUID?
  @State private var addingDevice: Bool
  @State private var pathInput: String
  @State private var currentFolder: RemoteFolder?
  @State private var error: String?
  @State private var unknownHostKey: RemoteHostKey?
  @State private var trustingHostKey = false
  @State private var pendingHostAction: PendingHostAction?
  @State private var lastRequestedPath: String?
  @State private var loading = false
  @State private var adding = false
  /// Bumped on every navigation, device change or dismissal so stale SSH replies are dropped.
  @State private var browseGeneration = 0
  @State private var browseTask: Task<Void, Never>?

  init(preview: PreviewState? = nil) {
    self.preview = preview
    _selectedDeviceID = State(initialValue: preview?.deviceID)
    _addingDevice = State(initialValue: preview?.addingDevice ?? false)
    _pathInput = State(initialValue: preview?.path ?? "~")
    _currentFolder = State(initialValue: preview?.folder)
    _error = State(initialValue: preview?.error)
    _unknownHostKey = State(initialValue: preview?.unknownHostKey)
  }

  private var selectedDevice: RemoteDevice? {
    if let selectedDeviceID, let match = model.config.devices.first(where: { $0.id == selectedDeviceID }) {
      return match
    }
    return model.config.devices.first
  }

  private var selectedDeviceEndpoint: RemoteDeviceEndpoint? {
    selectedDevice.map(RemoteDeviceEndpoint.init)
  }

  private var showingDeviceEditor: Bool {
    addingDevice || (model.config.devices.isEmpty && preview?.folder == nil)
  }

  private var trimmedPath: String {
    // A listed folder is used exactly as named, even with a space at its end.
    if let currentFolder, pathInput == currentFolder.path { return pathInput }
    return pathInput.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var parentFolderPath: String? {
    let base = currentFolder?.path ?? trimmedPath
    guard base.hasPrefix("/"), base != "/" else { return nil }
    let parent = URL(fileURLWithPath: base).deletingLastPathComponent().path
    return parent.isEmpty ? "/" : parent
  }

  /// Matching project already in Walrus for the currently targeted device and path.
  private var existingProject: Project? {
    guard let device = selectedDevice, !trimmedPath.isEmpty else { return nil }
    let place = RemoteLocation(deviceID: device.id, path: trimmedPath)
    return model.projects.first { $0.remote == place }
  }

  var body: some View {
    VStack(spacing: 0) {
      header
      Hairline()

      if showingDeviceEditor {
        inlineDeviceEditor
      } else {
        folderBrowser
        Hairline()
        footer
      }
    }
    .frame(width: 520)
    .background(Theme.bg)
    .onAppear {
      guard preview == nil else { return }
      if model.config.devices.isEmpty {
        addingDevice = true
      } else if let device = selectedDevice {
        selectedDeviceID = device.id
        loadFolder(pathInput, on: device)
      }
    }
    .onChange(of: selectedDeviceEndpoint) { old, new in
      guard preview == nil, !Snapshots.isIsolatedRun, old != new else { return }
      cancelBrowse()
      error = nil
      unknownHostKey = nil
      pendingHostAction = nil
      guard let device = selectedDevice else {
        selectedDeviceID = nil
        currentFolder = nil
        return
      }
      if old?.id != device.id {
        // The previously selected device was removed in Settings; switch cleanly to the new one.
        selectedDeviceID = device.id
        pathInput = "~"
        currentFolder = nil
        lastRequestedPath = nil
        if !addingDevice { loadFolder("~", on: device) }
      } else if !addingDevice {
        // The same device's address/port/key was edited in Settings; reload on the updated target.
        currentFolder = nil
        loadFolder(trimmedPath.isEmpty ? "~" : trimmedPath, on: device)
      }
    }
    .onDisappear {
      cancelBrowse()
    }
  }

  private var header: some View {
    HStack(spacing: 8) {
      Text(showingDeviceEditor ? "Add Remote Device" : "Add Remote Project")
        .font(Theme.ui(14, .semibold))
        .foregroundStyle(Theme.text)
      Spacer()
      Button {
        cancelBrowse()
        dismiss()
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(Theme.textMuted)
      }
      .buttonStyle(.plain)
      .help("Close")
      .accessibilityLabel("Close")
    }
    .padding(.horizontal, 18)
    .padding(.vertical, 13)
    .background(Theme.sidebar)
  }

  private var inlineDeviceEditor: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(
        model.config.devices.isEmpty
          ? "Add an SSH host first, then choose a folder on it. Agents keep working there when this Mac "
            + "sleeps or quits Walrus. Walrus uses this Mac’s SSH setup and stores no passwords."
          : "Add another SSH host to browse its folders. Agents keep working there when this Mac "
            + "sleeps or quits Walrus."
      )
      .font(Theme.ui(12))
      .foregroundStyle(Theme.textMuted)
      .fixedSize(horizontal: false, vertical: true)

      DeviceEditor(
        existing: nil,
        previewCheckState: preview?.editorCheckState,
        indented: false,
        saveTitle: "Add Device",
        needsCheck: true,
        onSave: { device in
          model.config.devices.append(device)
          model.saveConfig()
          selectedDeviceID = device.id
          addingDevice = false
          pathInput = "~"
          currentFolder = nil
          error = nil
          unknownHostKey = nil
          pendingHostAction = nil
          loadFolder("~", on: device)
        },
        onCancel: {
          if model.config.devices.isEmpty {
            dismiss()
          } else {
            addingDevice = false
            if currentFolder == nil && error == nil && unknownHostKey == nil, let device = selectedDevice {
              loadFolder(trimmedPath.isEmpty ? "~" : trimmedPath, on: device)
            }
          }
        },
        onRemove: nil
      )
    }
    .padding(18)
  }

  private var folderBrowser: some View {
    VStack(alignment: .leading, spacing: 14) {
      // Device picker + inline "Add Device…" trigger.
      VStack(alignment: .leading, spacing: 6) {
        SectionLabel("Device")
        HStack(spacing: 8) {
          Picker("Device", selection: deviceSelectionBinding) {
            ForEach(model.config.devices) { device in
              Text(deviceLabel(device)).tag(Optional(device.id))
            }
          }
          .labelsHidden()
          .pickerStyle(.menu)
          .disabled(adding || trustingHostKey)

          Button("Add Device…") {
            cancelBrowse()
            addingDevice = true
          }
          .disabled(adding || trustingHostKey)
          .fixedSize()
        }
      }

      // Folder path input, parent navigation and subfolder list.
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 8) {
          SectionLabel("Folder")
          Spacer()
          if let folder = currentFolder, folder.isRepository {
            HStack(spacing: 4) {
              Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 10, weight: .semibold))
              Text("Git repository")
                .font(Theme.ui(11, .medium))
            }
            .foregroundStyle(Theme.green)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Theme.green.opacity(0.14), in: Capsule())
          }
          if loading && currentFolder != nil {
            ProgressView().controlSize(.mini)
          }
        }

        HStack(spacing: 6) {
          Button {
            if let parent = parentFolderPath, let device = selectedDevice {
              loadFolder(parent, on: device)
            }
          } label: {
            Image(systemName: "arrow.up")
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(
                parentFolderPath == nil || loading || adding || trustingHostKey ? Theme.textFaint : Theme.textDim)
              .frame(width: 26, height: 26)
              .outlined(Theme.raised)
          }
          .buttonStyle(.plain)
          .disabled(parentFolderPath == nil || loading || adding || trustingHostKey)
          .help("Go to parent folder")
          .accessibilityLabel("Parent folder")

          TextField("Folder path", text: $pathInput, prompt: Text(verbatim: ""))
            .font(Theme.mono(12))
            .foregroundStyle(Theme.text)
            .overlay(alignment: .leading) {
              if pathInput.isEmpty {
                Text("~")
                  .font(Theme.mono(12))
                  .foregroundStyle(Theme.textMuted)
                  .allowsHitTesting(false)
                  .accessibilityHidden(true)
              }
            }
            .labelsHidden()
            .settingsField()
            .autocorrectionDisabled()
            .disabled(adding || trustingHostKey)
            .onSubmit { browseCurrentPath() }

          Button("Open") { browseCurrentPath() }
            .disabled(loading || adding || trustingHostKey || selectedDevice == nil || trimmedPath.isEmpty)
            .fixedSize()
        }

        if let key = unknownHostKey, let device = selectedDevice, currentFolder == nil {
          HostKeyConfirmationCard(
            destination: device.destination,
            key: key,
            trusting: trustingHostKey,
            onTrust: { trustHostKey(key, on: device) },
            onDismiss: {
              unknownHostKey = nil
              pendingHostAction = nil
            }
          )
        } else {
          folderListBox

          if let key = unknownHostKey, let device = selectedDevice {
            HostKeyConfirmationCard(
              destination: device.destination,
              key: key,
              trusting: trustingHostKey,
              onTrust: { trustHostKey(key, on: device) },
              onDismiss: {
                unknownHostKey = nil
                pendingHostAction = nil
              }
            )
          }
        }

        if let error {
          HStack(alignment: .top, spacing: 6) {
            Image(systemName: "xmark.octagon.fill")
              .font(.system(size: 11))
              .foregroundStyle(Theme.red)
              .padding(.top, 1)
            Text(error)
              .font(Theme.ui(11.5))
              .foregroundStyle(Theme.red)
              .fixedSize(horizontal: false, vertical: true)
              .textSelection(.enabled)
            Spacer(minLength: 4)
            if !loading && !adding && !trustingHostKey && selectedDevice != nil {
              Button("Retry") { retryLastPath() }
                .font(Theme.ui(11.5))
                .fixedSize()
            }
          }
          .padding(9)
          .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
          .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.red.opacity(0.35), lineWidth: 1))
        }
      }
    }
    .padding(18)
  }

  private var folderListBox: some View {
    Group {
      if loading && currentFolder == nil {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text(selectedDevice.map { "Connecting to \($0.displayName)…" } ?? "Loading…")
            .font(Theme.ui(12))
            .foregroundStyle(Theme.textMuted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if let folder = currentFolder {
        if folder.folders.isEmpty {
          VStack(spacing: 4) {
            Text("No subfolders here")
              .font(Theme.ui(12, .medium))
              .foregroundStyle(Theme.textMuted)
            if folder.isRepository {
              Text("This folder is a Git repository and ready to add.")
                .font(Theme.ui(11))
                .foregroundStyle(Theme.textFaint)
            }
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          ScrollView {
            // Fixed-height single-line folder rows.
            LazyVStack(spacing: 1) {
              ForEach(folder.folders, id: \.self) { name in
                RemoteFolderRow(name: name) {
                  guard !loading, !adding, !trustingHostKey, let device = selectedDevice else { return }
                  let next = folder.path == "/" ? "/\(name)" : "\(folder.path)/\(name)"
                  loadFolder(next, on: device)
                }
              }
            }
            .padding(5)
          }
          .opacity(loading ? 0.6 : 1)
        }
      } else {
        Text("Enter a path starting with / or ~ and click Open.")
          .font(Theme.ui(12))
          .foregroundStyle(Theme.textMuted)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .frame(height: 210)
    .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.radius))
    .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border, lineWidth: 1))
  }

  private var footer: some View {
    let existing = existingProject
    let canSubmit =
      selectedDevice != nil && !adding && !trustingHostKey && unknownHostKey == nil && !trimmedPath.isEmpty
    return HStack(spacing: 10) {
      if adding {
        ProgressView().controlSize(.small)
        Text("Resolving folder…")
          .font(Theme.ui(11.5))
          .foregroundStyle(Theme.textMuted)
      } else if !trimmedPath.isEmpty {
        VStack(alignment: .leading, spacing: 1) {
          Text(trimmedPath)
            .font(Theme.mono(11))
            .foregroundStyle(Theme.textMuted)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(trimmedPath)
          if existing != nil {
            Text("Already in Walrus")
              .font(Theme.ui(10.5, .medium))
              .foregroundStyle(Theme.textDim)
          }
        }
      }
      Spacer(minLength: 8)
      Button("Cancel") {
        cancelBrowse()
        dismiss()
      }
      .buttonStyle(.plain)
      .font(Theme.ui(12, .medium))
      .foregroundStyle(Theme.textDim)
      .padding(.horizontal, 12)
      .padding(.vertical, 6)
      .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.radius))
      .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border, lineWidth: 1))
      .keyboardShortcut(.cancelAction)

      Button {
        if let existing {
          cancelBrowse()
          model.switchProject(existing.id)
          dismiss()
        } else {
          addProject()
        }
      } label: {
        Text(existing != nil ? "Open Project" : "Add Project")
          .font(Theme.ui(12, .semibold))
          .foregroundStyle(canSubmit ? Theme.onAccent : Theme.textDim)
          .padding(.horizontal, 14)
          .padding(.vertical, 6)
          .background(
            canSubmit ? Theme.accent : Theme.raised,
            in: RoundedRectangle(cornerRadius: Theme.radius)
          )
          .overlay(
            RoundedRectangle(cornerRadius: Theme.radius)
              .stroke(canSubmit ? Color.clear : Theme.border, lineWidth: 1)
          )
      }
      .buttonStyle(.plain)
      .disabled(!canSubmit)
    }
    .padding(.horizontal, 18)
    .padding(.vertical, 12)
    .background(Theme.sidebar)
  }

  private var deviceSelectionBinding: Binding<UUID?> {
    Binding(
      get: { selectedDevice?.id },
      set: { newID in
        guard newID != selectedDevice?.id, let newID,
          let device = model.config.devices.first(where: { $0.id == newID })
        else { return }
        selectedDeviceID = newID
        pathInput = "~"
        currentFolder = nil
        error = nil
        unknownHostKey = nil
        pendingHostAction = nil
        lastRequestedPath = nil
        loadFolder("~", on: device)
      })
  }

  private func deviceLabel(_ device: RemoteDevice) -> String {
    if device.displayName == device.destination { return device.destination }
    return "\(device.displayName) (\(device.destination))"
  }

  private func browseCurrentPath() {
    guard let device = selectedDevice else { return }
    let target = trimmedPath.isEmpty ? "~" : trimmedPath
    loadFolder(target, on: device)
  }

  private func retryLastPath() {
    guard let device = selectedDevice else { return }
    let target = lastRequestedPath ?? (trimmedPath.isEmpty ? "~" : trimmedPath)
    loadFolder(target, on: device)
  }

  private func cancelBrowse() {
    browseGeneration += 1
    browseTask?.cancel()
    browseTask = nil
    loading = false
    adding = false
    trustingHostKey = false
  }

  private func loadFolder(_ path: String, on device: RemoteDevice) {
    guard preview == nil, !Snapshots.isIsolatedRun else { return }
    cancelBrowse()
    let gen = browseGeneration
    loading = true
    error = nil
    unknownHostKey = nil
    pendingHostAction = nil
    lastRequestedPath = path
    let shown = pathInput
    browseTask = Task {
      let result = await Task.detached(priority: .userInitiated) {
        RemoteConnection.folder(path, on: device)
      }.value
      guard !Task.isCancelled, gen == browseGeneration else { return }
      loading = false
      switch result {
      case .success(let folder):
        currentFolder = folder
        // Not over what was typed while this was loading.
        if pathInput == shown { pathInput = folder.path }
        error = nil
      case .failure(let err) where err.kind == .unknownHost:
        await promptUnknownHostKey(on: device, action: .browse(path), generation: gen)
      case .failure(let err):
        error = err.message
      }
    }
  }

  /// Resolves the typed folder again on the device before adding, so symlinks, `~`, and any
  /// unsubmitted edits always become a verified absolute path.
  private func addProject() {
    guard preview == nil, !Snapshots.isIsolatedRun, let device = selectedDevice else { return }
    let target = trimmedPath.isEmpty ? "~" : trimmedPath
    cancelBrowse()
    let gen = browseGeneration
    adding = true
    error = nil
    unknownHostKey = nil
    pendingHostAction = nil
    lastRequestedPath = target
    browseTask = Task {
      let result = await Task.detached(priority: .userInitiated) {
        RemoteConnection.folder(target, on: device)
      }.value
      guard !Task.isCancelled, gen == browseGeneration else { return }
      switch result {
      case .success(let folder):
        currentFolder = folder
        pathInput = folder.path
        let place = RemoteLocation(deviceID: device.id, path: folder.path)
        if let existing = model.projects.first(where: { $0.remote == place }) {
          adding = false
          model.switchProject(existing.id)
          dismiss()
          return
        }
        do {
          try model.addRemoteProject(on: device, folder: folder.path)
          adding = false
          dismiss()
        } catch {
          self.error = error.localizedDescription
          adding = false
        }
      case .failure(let err) where err.kind == .unknownHost:
        adding = false
        await promptUnknownHostKey(on: device, action: .add(target), generation: gen)
      case .failure(let err):
        error = err.message
        adding = false
      }
    }
  }

  @MainActor
  private func promptUnknownHostKey(
    on device: RemoteDevice, action: PendingHostAction, generation gen: Int
  ) async {
    loading = true
    let key = await Task.detached(priority: .userInitiated) {
      RemoteConnection.unknownHostKey(of: device)
    }.value
    guard !Task.isCancelled, gen == browseGeneration else { return }
    loading = false
    if let key {
      pendingHostAction = action
      unknownHostKey = key
    } else {
      error = RemoteSSHCommands.unknownHostFallbackMessage(for: device, retryAction: "try again")
    }
  }

  private func trustHostKey(_ key: RemoteHostKey, on device: RemoteDevice) {
    guard preview == nil, !Snapshots.isIsolatedRun else { return }
    let action = pendingHostAction ?? .browse(lastRequestedPath ?? (trimmedPath.isEmpty ? "~" : trimmedPath))
    cancelBrowse()
    let gen = browseGeneration
    trustingHostKey = true
    error = nil
    browseTask = Task {
      let trustError = await Task.detached(priority: .userInitiated) {
        RemoteConnection.trust(key, of: device)
      }.value
      guard !Task.isCancelled, gen == browseGeneration else { return }
      trustingHostKey = false
      if let trustError {
        unknownHostKey = nil
        pendingHostAction = nil
        error = trustError.message
        return
      }
      unknownHostKey = nil
      pendingHostAction = nil
      switch action {
      case .browse(let path):
        loadFolder(path, on: device)
      case .add(let path):
        pathInput = path
        addProject()
      }
    }
  }
}

private struct RemoteFolderRow: View {
  let name: String
  let action: () -> Void
  @State private var hover = false

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Theme.radius)
    Button(action: action) {
      HStack(spacing: 8) {
        Image(systemName: "folder")
          .font(.system(size: 12))
          .foregroundStyle(Theme.textMuted)
          .frame(width: 16)
        Text(name)
          .font(Theme.ui(12.5))
          .foregroundStyle(Theme.text)
          .lineLimit(1)
        Spacer(minLength: 8)
        Image(systemName: "chevron.right")
          .font(.system(size: 9, weight: .semibold))
          .foregroundStyle(Theme.textFaint)
      }
      .padding(.horizontal, 8)
      .frame(height: 28)
      .background(hover ? Theme.raised : .clear, in: shape)
      .contentShape(shape)
    }
    .buttonStyle(.plain)
    .onHover { hover = $0 }
  }
}
