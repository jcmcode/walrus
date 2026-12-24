import SwiftUI
import WalrusCore

/// "Copies on Devices…": where else a local project's repository is, so its chats can run there.
struct CopiesSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  let project: Project
  @State private var deviceID: UUID?
  @State private var folder: String
  @State private var working = false
  @State private var error: String?
  @State private var removing: RemoteCopy?
  /// A device this Mac hasn't connected to: the key to confirm before trying again.
  @State private var hostKey: RemoteHostKey?

  /// Snapshots pass a state to show.
  init(project: Project, previewWorking: Bool = false, previewError: String? = nil, previewHostKey: RemoteHostKey? = nil) {
    self.project = project
    _folder = State(initialValue: "~/" + (project.path as NSString).lastPathComponent)
    _working = State(initialValue: previewWorking)
    _error = State(initialValue: previewError)
    _hostKey = State(initialValue: previewHostKey)
  }

  private var current: Project { model.projects.first { $0.id == project.id } ?? project }
  private var devices: [RemoteDevice] { model.config.devices }
  private var device: RemoteDevice? { devices.first { $0.id == deviceID } ?? devices.first }
  private var trimmedFolder: String { folder.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("Copies on Devices").font(Theme.ui(15, .semibold))
        Spacer()
        Text(project.name).foregroundStyle(Theme.textMuted).lineLimit(1)
      }
      Text("A chat can work on one of these copies instead of this Mac. Each gets its own branch and worktree there, and you bring the branch back when it’s ready.")
        .foregroundStyle(Theme.textDim)
        .fixedSize(horizontal: false, vertical: true)

      let copies = current.copies ?? []
      if !copies.isEmpty {
        VStack(spacing: 0) {
          ForEach(copies) { copy in
            if copy.id != copies.first?.id { Hairline() }
            row(copy)
          }
        }
        .outlined(Theme.panel, radius: Theme.radius)
      }

      if devices.isEmpty {
        HStack(spacing: 6) {
          Text("Add a device first.").foregroundStyle(Theme.textMuted)
          DevicesSettingsButton()
        }
      } else {
        add
      }

      if let hostKey, let device {
        HostKeyConfirmationCard(
          destination: device.destination, key: hostKey, trusting: working,
          onTrust: { trust(hostKey, on: device) }, onDismiss: { self.hostKey = nil })
      }

      if let error {
        HStack(alignment: .top, spacing: 6) {
          Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).padding(.top, 1)
          Text(error).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Theme.red)
      }

      HStack {
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
      }
    }
    .font(Theme.ui(12))
    .foregroundStyle(Theme.text)
    .padding(18)
    .frame(width: 460)
    .background(Theme.sidebar)
    // Setting up a new copy sends the repository's history; closing would hide how it went.
    .interactiveDismissDisabled(working)
    .confirmationDialog(
      "Remove this copy from Walrus?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
      presenting: removing
    ) { copy in
      Button("Remove Copy", role: .destructive) { model.removeCopy(copy, from: current) }
    } message: { copy in
      let count = model.threads(using: copy, in: current).count
      Text("Nothing on the device changes."
        + (count == 0 ? "" : " \(count) \(count == 1 ? "chat works" : "chats work") there and can only be read until you add the same folder again."))
    }
  }

  private func row(_ copy: RemoteCopy) -> some View {
    let device = devices.first { $0.id == copy.location.deviceID }
    return HStack(spacing: 8) {
      Image(systemName: DeviceBadge.symbol).font(.system(size: 12)).foregroundStyle(Theme.textDim)
      VStack(alignment: .leading, spacing: 1) {
        Text(device?.displayName ?? "A removed device").font(Theme.ui(12.5, .medium)).lineLimit(1)
        Text(copy.location.path).font(Theme.mono(10.5)).foregroundStyle(Theme.textMuted)
          .lineLimit(1).truncationMode(.middle).help(copy.location.path)
      }
      Spacer(minLength: 8)
      Button("Remove") { removing = copy }.disabled(working)
        .accessibilityLabel("Remove the copy on \(device?.displayName ?? "a removed device")")
    }
    .padding(.horizontal, 10).padding(.vertical, 8)
  }

  private var add: some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionLabel("Add a copy")
      HStack(spacing: 8) {
        Picker("Device", selection: Binding(get: { device?.id }, set: { (deviceID, hostKey, error) = ($0, nil, nil) })) {
          ForEach(devices) { Text($0.displayName).tag(Optional($0.id)) }
        }
        .labelsHidden().fixedSize()
        TextField("Folder", text: $folder)
          .textFieldStyle(.plain)
          .font(Theme.mono(11.5))
          .foregroundStyle(working ? Theme.textMuted : Theme.text)
          .padding(.horizontal, 8).frame(height: 26)
          .outlined(Theme.raised, radius: Theme.radius)
          .onSubmit(create)
        Button("Add") { create() }.disabled(working || trimmedFolder.isEmpty)
      }
      .disabled(working)
      if working {
        HStack(spacing: 6) {
          ProgressView().controlSize(.small)
          Text("Setting up the copy on \(device?.displayName ?? "the device"). A large repository can take a few minutes.")
            .foregroundStyle(Theme.textMuted)
        }
      } else {
        Text("An empty or new folder is filled from this Mac over SSH, with no GitHub sign-in needed there. A folder that already has this repository is used as it is.")
          .font(Theme.ui(11)).foregroundStyle(Theme.textMuted)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func create() {
    guard !working, let device, !trimmedFolder.isEmpty else { return }
    working = true
    (error, hostKey) = (nil, nil)
    let target = trimmedFolder
    Task {
      if let failure = await model.addCopy(of: current, on: device, folder: target) {
        if failure.kind == .unknownHost {
          hostKey = await Task.detached(priority: .userInitiated) { RemoteConnection.unknownHostKey(of: device) }.value
        }
        if hostKey == nil { error = failure.message }
      }
      working = false
    }
  }

  private func trust(_ key: RemoteHostKey, on device: RemoteDevice) {
    guard !working else { return }
    working = true
    Task {
      let failure = await Task.detached(priority: .userInitiated) { RemoteConnection.trust(key, of: device) }.value
      working = false
      hostKey = nil
      if let failure { error = failure.message } else { create() }
    }
  }
}
