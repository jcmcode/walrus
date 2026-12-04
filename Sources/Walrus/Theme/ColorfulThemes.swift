import SwiftUI

extension ThemePalette {
  static let gumball = ThemePalette(
    id: "gumball", name: "Gumball", tagline: "Raspberry buttons in a lilac candy jar.",
    isLight: true, uiDesign: .rounded, radiusScale: 2.4, artwork: .bubbles, finish: .enamel, springyIcons: true,
    bg: Color(hex: 0xFFF2F7), sidebar: Color(hex: 0xF0DAFA), panel: Color(hex: 0xFFFBFF),
    raised: Color(hex: 0xF7DFEE), selected: Color(hex: 0xF2C7E6), border: Color(hex: 0xE6BBD9),
    borderStrong: Color(hex: 0xC087B2),
    text: Color(hex: 0x421735), textDim: Color(hex: 0x673453), textMuted: Color(hex: 0x784767),
    textFaint: Color(hex: 0x955D82),
    green: Color(hex: 0x087451), red: Color(hex: 0xAF2345), amber: Color(hex: 0x91500D),
    blue: Color(hex: 0x305AB8), purple: Color(hex: 0x8240AE), cyan: Color(hex: 0x096F82),
    accentHex: "#AE1465")

  static let rollerDisco = ThemePalette(
    id: "roller-disco", name: "Roller Disco", tagline: "A mirror ball over a violet dance floor.",
    uiDesign: .rounded, radiusScale: 2.1, glow: true, artwork: .mirrorBall, finish: .prism, springyIcons: true,
    bg: Color(hex: 0x1C1036), sidebar: Color(hex: 0x321855), panel: Color(hex: 0x38204F),
    raised: Color(hex: 0x42265D), selected: Color(hex: 0x51336F), border: Color(hex: 0x594075),
    borderStrong: Color(hex: 0x82639E),
    text: Color(hex: 0xFFF2FF), textDim: Color(hex: 0xE3C7F7), textMuted: Color(hex: 0xC6A6DC),
    textFaint: Color(hex: 0xAC89C5),
    green: Color(hex: 0xA8F774), red: Color(hex: 0xFF93AE), amber: Color(hex: 0xFFD260),
    blue: Color(hex: 0x8DBBFF), purple: Color(hex: 0xDB9FFF), cyan: Color(hex: 0x61F2E2),
    accentHex: "#FF83D9")

  static let seaGlass = ThemePalette(
    id: "sea-glass", name: "Sea Glass", tagline: "Your desktop through a sheet of tidal green.",
    material: .clearGlass, uiDesign: .rounded, radiusScale: 2, finish: .inlay,
    bg: Color(hex: 0x062A32, alpha: 0.20), sidebar: Color(hex: 0x03232C, alpha: 0.70),
    panel: Color(hex: 0x173F46, alpha: 0.62), raised: Color(hex: 0xB9EEE5, alpha: 0.08),
    selected: Color(hex: 0x356462, alpha: 0.65), border: Color(hex: 0xB5FFEF, alpha: 0.22),
    borderStrong: Color(hex: 0xCAFFF5, alpha: 0.40),
    text: Color(hex: 0xF4FFF9), textDim: Color(hex: 0xE1FAF3), textMuted: Color(hex: 0xD0ECE5),
    textFaint: Color(hex: 0xB0D2CC),
    green: Color(hex: 0xA1F9C2), red: Color(hex: 0xFFADB3), amber: Color(hex: 0xFFDEA1),
    blue: Color(hex: 0xA8D9FF), purple: Color(hex: 0xDDC4FF), cyan: Color(hex: 0x8BEAF4),
    accentHex: "#89FFDC")

  static let citrusPress = ThemePalette(
    id: "citrus-press", name: "Citrus Press", tagline: "Lemon paper, lime rind, blood-orange ink.",
    isLight: true, uiDesign: .rounded, radiusScale: 2.1, artwork: .citrus, finish: .paper, springyIcons: true,
    bg: Color(hex: 0xFFFADE), sidebar: Color(hex: 0xEBEFAD), panel: Color(hex: 0xFFFFEC),
    raised: Color(hex: 0xF1EDBE), selected: Color(hex: 0xE1E49C), border: Color(hex: 0xD4D39F),
    borderStrong: Color(hex: 0xABAD6F),
    text: Color(hex: 0x33351C), textDim: Color(hex: 0x515233), textMuted: Color(hex: 0x656340),
    textFaint: Color(hex: 0x7D7954),
    green: Color(hex: 0x3E691D), red: Color(hex: 0xAD3036), amber: Color(hex: 0x935508),
    blue: Color(hex: 0x2B5F9C), purple: Color(hex: 0x804780), cyan: Color(hex: 0x046C64),
    accentHex: "#AC3B0F")

  static let koiPond = ThemePalette(
    id: "koi-pond", name: "Koi Pond", tagline: "Vermilion koi in deep jade water.",
    radiusScale: 1.8, artwork: .koi, finish: .matte,
    bg: Color(hex: 0x0F2828), sidebar: Color(hex: 0x123836), panel: Color(hex: 0x193331),
    raised: Color(hex: 0x21403B), selected: Color(hex: 0x2A5047), border: Color(hex: 0x34564E),
    borderStrong: Color(hex: 0x547B6E),
    text: Color(hex: 0xF4F2DA), textDim: Color(hex: 0xCCDCC4), textMuted: Color(hex: 0xA6C1AD),
    textFaint: Color(hex: 0x81A496),
    green: Color(hex: 0xA8DC8C), red: Color(hex: 0xFF9C87), amber: Color(hex: 0xEFC881),
    blue: Color(hex: 0x8FC9E7), purple: Color(hex: 0xCFB2DB), cyan: Color(hex: 0x7FD6CD),
    accentHex: "#FFA271")

  static let pitLane = ThemePalette(
    id: "pit-lane", name: "Pit Lane", tagline: "Signal red and checks on powder blue.",
    isLight: true, uiDesign: .monospaced, radiusScale: 1.2, artwork: .checks, finish: .racing,
    bg: Color(hex: 0xF2F7FE), sidebar: Color(hex: 0xC9E0F6), panel: Color(hex: 0xFBFCFF),
    raised: Color(hex: 0xDEEBFA), selected: Color(hex: 0xBBD6EC), border: Color(hex: 0xB3CADA),
    borderStrong: Color(hex: 0x7C98AF),
    text: Color(hex: 0x102844), textDim: Color(hex: 0x304760), textMuted: Color(hex: 0x46607B),
    textFaint: Color(hex: 0x627994),
    green: Color(hex: 0x00694D), red: Color(hex: 0xAF2732), amber: Color(hex: 0x8A5000),
    blue: Color(hex: 0x184FA6), purple: Color(hex: 0x75479B), cyan: Color(hex: 0x006779),
    accentHex: "#B62C1D")

  static let sundown = ThemePalette(
    id: "sundown", name: "Sundown", tagline: "A tangerine sun sinking into mulberry.",
    uiDesign: .rounded, radiusScale: 1.8, artwork: .sunset, finish: .prism,
    bg: Color(hex: 0x301B27), sidebar: Color(hex: 0x452234), panel: Color(hex: 0x422632),
    raised: Color(hex: 0x50303A), selected: Color(hex: 0x653849), border: Color(hex: 0x6B4051),
    borderStrong: Color(hex: 0x945E6D),
    text: Color(hex: 0xFFF1DE), textDim: Color(hex: 0xEACAC2), textMuted: Color(hex: 0xD1ACA8),
    textFaint: Color(hex: 0xB28D93),
    green: Color(hex: 0xBDDC92), red: Color(hex: 0xFF9891), amber: Color(hex: 0xFFD184),
    blue: Color(hex: 0xACCAFF), purple: Color(hex: 0xE2A9E0), cyan: Color(hex: 0x9EDBD5),
    accentHex: "#FFBE73")
}
