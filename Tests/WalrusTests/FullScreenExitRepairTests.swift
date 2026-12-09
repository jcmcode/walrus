import CoreGraphics
import Foundation
import WalrusCore

func fullScreenExitRepairTests(_ t: T) throws {
  let laptop = CGSize(width: 1728, height: 1117)
  let external = CGSize(width: 2560, height: 1440)
  let screens = [laptop, external]
  func facts(
    existedBefore: Bool = false, isVisible: Bool = true, isTitled: Bool = false, hasIdentifier: Bool = false,
    isNormalLevel: Bool = true, size: CGSize = CGSize(width: 1728, height: 1117)
  ) -> FullScreenExitRepair.WindowFacts {
    .init(
      existedBefore: existedBefore, isVisible: isVisible, isTitled: isTitled, hasIdentifier: hasIdentifier,
      isNormalLevel: isNormalLevel, size: size)
  }
  func leftover(_ w: FullScreenExitRepair.WindowFacts) -> Bool { FullScreenExitRepair.isLeftover(w, screens: screens) }

  // The picture AppKit leaves behind: new, on screen, borderless, anonymous, the size of a screen.
  t.expect(leftover(facts()))
  t.expect(leftover(facts(size: external)), "on either screen")
  // Anything that misses one condition is someone's real window and is left alone.
  t.expect(!leftover(facts(existedBefore: true)), "was already there")
  t.expect(!leftover(facts(isVisible: false)), "already gone")
  t.expect(!leftover(facts(isTitled: true)), "a titled window")
  t.expect(!leftover(facts(hasIdentifier: true)), "a SwiftUI scene window")
  t.expect(!leftover(facts(isNormalLevel: false)), "a floating window")
  t.expect(!leftover(facts(size: CGSize(width: 269, height: 32))), "the island")
  t.expect(!leftover(facts(size: CGSize(width: 1728, height: 1085))), "the screen below the menu bar")
  t.expect(!FullScreenExitRepair.isLeftover(facts(), screens: []), "no screens")

  // The window comes back only when nothing the user did explains it being off screen.
  func restore(visible: Bool = false, mini: Bool = false, hidden: Bool = false, closed: Bool = false) -> Bool {
    FullScreenExitRepair.shouldRestore(isVisible: visible, isMiniaturized: mini, appHidden: hidden, closed: closed)
  }
  t.expect(restore())
  t.expect(!restore(visible: true))
  t.expect(!restore(mini: true))
  t.expect(!restore(hidden: true))
  t.expect(!restore(closed: true))
  // A stuck exit is declared well after a healthy one would have ended.
  t.expect(FullScreenExitRepair.stallDeadline >= 3)
}
