import SwiftUI

extension ThemePalette {
  static let gumball = ThemePalette(
    id: "gumball", name: "Gumball", tagline: "Raspberry buttons in a lilac candy jar.",
    isLight: true, uiDesign: .rounded, radiusScale: 1.55, artwork: .bubbles, finish: .enamel, springyIcons: true,
    bg: Color(hex: 0xFBF7FA), sidebar: Color(hex: 0xF0E7F2), panel: Color(hex: 0xFFFBFF),
    raised: Color(hex: 0xEDE4EE), selected: Color(hex: 0xE5D5E4), border: Color(hex: 0xD5C4D3),
    borderStrong: Color(hex: 0xC087B2),
    text: Color(hex: 0x33232E), textDim: Color(hex: 0x55424E), textMuted: Color(hex: 0x624E5B),
    textFaint: Color(hex: 0x685562),
    green: Color(hex: 0x076C4B), red: Color(hex: 0xAF2345), amber: Color(hex: 0x8E4E0D),
    blue: Color(hex: 0x3059B6), purple: Color(hex: 0x813FAC), cyan: Color(hex: 0x086779),
    accentHex: "#AE1465")

  static let rollerDisco = ThemePalette(
    id: "roller-disco", name: "Roller Disco", tagline: "A mirror ball over a violet dance floor.",
    uiDesign: .rounded, radiusScale: 1.45, artwork: .mirrorBall, finish: .prism, springyIcons: true,
    bg: Color(hex: 0x1A1722), sidebar: Color(hex: 0x25202F), panel: Color(hex: 0x2D2637),
    raised: Color(hex: 0x342D40), selected: Color(hex: 0x403549), border: Color(hex: 0x4B4157),
    borderStrong: Color(hex: 0x82639E),
    text: Color(hex: 0xFFF2FF), textDim: Color(hex: 0xE3C7F7), textMuted: Color(hex: 0xC6A6DC),
    textFaint: Color(hex: 0xB6A8C3),
    green: Color(hex: 0xA8F774), red: Color(hex: 0xFF93AE), amber: Color(hex: 0xFFD260),
    blue: Color(hex: 0x8DBBFF), purple: Color(hex: 0xDB9FFF), cyan: Color(hex: 0x61F2E2),
    accentHex: "#EE9CD3")

  static let seaGlass = ThemePalette(
    id: "sea-glass", name: "Sea Glass", tagline: "Your desktop through a sheet of tidal green.",
    material: .transparent, adjustableSurfaces: true, radiusScale: 1.35,
    bg: Color(hex: 0x0E2024), sidebar: Color(hex: 0x152B2F),
    panel: Color(hex: 0x1C3337), raised: Color(hex: 0x253D40),
    selected: Color(hex: 0x30474B), border: Color(hex: 0x385054),
    borderStrong: Color(hex: 0x577478),
    text: Color(hex: 0xF4FFF9), textDim: Color(hex: 0xE1FAF3), textMuted: Color(hex: 0xD0ECE5),
    textFaint: Color(hex: 0xB6D5D0),
    green: Color(hex: 0xA1F9C2), red: Color(hex: 0xFFBEC3), amber: Color(hex: 0xFFDEA1),
    blue: Color(hex: 0xA8D9FF), purple: Color(hex: 0xDDC4FF), cyan: Color(hex: 0x8BEAF4),
    accentHex: "#89FFDC")

  static let citrusPress = ThemePalette(
    id: "citrus-press", name: "Citrus Press", tagline: "Lemon paper, lime rind, blood-orange ink.",
    isLight: true, uiDesign: .rounded, radiusScale: 1.45, artwork: .citrus, finish: .paper, springyIcons: true,
    bg: Color(hex: 0xFBFAF1), sidebar: Color(hex: 0xECEEDC), panel: Color(hex: 0xFFFFF7),
    raised: Color(hex: 0xEBEBD9), selected: Color(hex: 0xDBDFC6), border: Color(hex: 0xC9CBB3),
    borderStrong: Color(hex: 0xABAD6F),
    text: Color(hex: 0x33351C), textDim: Color(hex: 0x515233), textMuted: Color(hex: 0x575842),
    textFaint: Color(hex: 0x5F6049),
    green: Color(hex: 0x3E691D), red: Color(hex: 0xAD3036), amber: Color(hex: 0x8D5208),
    blue: Color(hex: 0x2B5F9C), purple: Color(hex: 0x804780), cyan: Color(hex: 0x046C64),
    accentHex: "#AC3B0F")

  static let koiPond = ThemePalette(
    id: "koi-pond", name: "Koi Pond", tagline: "Vermilion koi in deep jade water.",
    radiusScale: 1.45, artwork: .koi, finish: .matte,
    bg: Color(hex: 0x142222), sidebar: Color(hex: 0x1B2E2B), panel: Color(hex: 0x233531),
    raised: Color(hex: 0x2A3D38), selected: Color(hex: 0x354840), border: Color(hex: 0x34564E),
    borderStrong: Color(hex: 0x547B6E),
    text: Color(hex: 0xF4F2DA), textDim: Color(hex: 0xCCDCC4), textMuted: Color(hex: 0xA6C1AD),
    textFaint: Color(hex: 0xA4BAAE),
    green: Color(hex: 0xA8DC8C), red: Color(hex: 0xFF9C87), amber: Color(hex: 0xEFC881),
    blue: Color(hex: 0x8FC9E7), purple: Color(hex: 0xCFB2DB), cyan: Color(hex: 0x7FD6CD),
    accentHex: "#FFA271")

  static let pitLane = ThemePalette(
    id: "pit-lane", name: "Pit Lane", tagline: "Signal red and checks on powder blue.",
    isLight: true, uiDesign: .monospaced, radiusScale: 1.2, artwork: .checks, finish: .racing,
    bg: Color(hex: 0xF2F7FE), sidebar: Color(hex: 0xE0EAF3), panel: Color(hex: 0xFBFCFF),
    raised: Color(hex: 0xE6EDF4), selected: Color(hex: 0xCEDDEB), border: Color(hex: 0xB3CADA),
    borderStrong: Color(hex: 0x7C98AF),
    text: Color(hex: 0x102844), textDim: Color(hex: 0x304760), textMuted: Color(hex: 0x435C76),
    textFaint: Color(hex: 0x4C5D70),
    green: Color(hex: 0x00694D), red: Color(hex: 0xAF2732), amber: Color(hex: 0x8A5000),
    blue: Color(hex: 0x184FA6), purple: Color(hex: 0x75479B), cyan: Color(hex: 0x006779),
    accentHex: "#B62C1D")

  static let sundown = ThemePalette(
    id: "sundown", name: "Sundown", tagline: "A tangerine sun sinking into mulberry.",
    uiDesign: .rounded, radiusScale: 1.45, artwork: .sunset, finish: .prism,
    bg: Color(hex: 0x251C22), sidebar: Color(hex: 0x30252D), panel: Color(hex: 0x382A31),
    raised: Color(hex: 0x413239), selected: Color(hex: 0x4C3A42), border: Color(hex: 0x6B4051),
    borderStrong: Color(hex: 0x945E6D),
    text: Color(hex: 0xFFF1DE), textDim: Color(hex: 0xEACAC2), textMuted: Color(hex: 0xD1ACA8),
    textFaint: Color(hex: 0xC2ACB0),
    green: Color(hex: 0xBDDC92), red: Color(hex: 0xFF9891), amber: Color(hex: 0xFFD184),
    blue: Color(hex: 0xACCAFF), purple: Color(hex: 0xE2A9E0), cyan: Color(hex: 0x9EDBD5),
    accentHex: "#FFBE73")
}
