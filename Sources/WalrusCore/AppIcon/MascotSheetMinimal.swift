extension MascotGlyphs {
  static let minimalSheet = lineStyles + #"""

    <glyph id="stache-and-tusks" name="Stache &amp; Tusks" detail="All you really need">
      <path class="w-fill" d="M 50 25 C 41 18, 22 22, 15 35 C 11 43, 17 49, 25 47 C 34 45, 44 43, 50 38 C 56 43, 66 45, 75 47 C 83 49, 89 43, 85 35 C 78 22, 59 18, 50 25 Z"/>
      <path class="w-fill" d="M 32 51 L 45 47 C 46 65, 45 78, 41 87 C 35 78, 32 66, 32 51 Z"/>
      <path class="w-fill" d="M 68 51 L 55 47 C 54 65, 55 78, 59 87 C 65 78, 68 66, 68 51 Z"/>
    </glyph>

    <glyph id="just-tusks" name="Just Tusks" detail="Two strokes of ivory">
      <path class="w-fill" d="M 22 14 C 32 11, 42 13, 46 17 C 48 44, 46 70, 40 89 C 28 72, 20 42, 22 14 Z"/>
      <path class="w-fill" d="M 78 14 C 68 11, 58 13, 54 17 C 52 44, 54 70, 60 89 C 72 72, 80 42, 78 14 Z"/>
    </glyph>

    <glyph id="monogram" name="Monogram" detail="W with tusks">
      <path class="w-fill" d="M 9 17 L 23 17 L 33 56 L 45 24 L 55 24 L 67 56 L 77 17 L 91 17 L 72 88 C 70 91, 67 91, 65.5 88 L 50 48 L 34.5 88 C 33 91, 30 91, 28 88 Z"/>
    </glyph>

    <glyph id="line-monogram" name="Line Monogram" detail="A smiling W">
      <circle class="w-fill" cx="34" cy="26" r="4.5"/>
      <circle class="w-fill" cx="66" cy="26" r="4.5"/>
      <path class="w-stroke" d="M 14 42 C 18 66, 24 84, 31 84 C 39 84, 46 66, 50 48 C 54 66, 61 84, 69 84 C 76 84, 82 66, 86 42"/>
    </glyph>

    <glyph id="round-face" name="Round Face" detail="A perfect circle">
      <path class="d-fill-w-stroke" d="M 38 64 C 38 77, 40 87, 43 87 C 45.5 87, 46.5 77, 46.5 62"/>
      <path class="d-fill-w-stroke" d="M 62 64 C 62 77, 60 87, 57 87 C 54.5 87, 53.5 77, 53.5 62"/>
      <circle class="d-fill-w-stroke" cx="50" cy="41" r="30"/>
      <circle class="w-fill" cx="38" cy="34" r="3.4"/>
      <circle class="w-fill" cx="62" cy="34" r="3.4"/>
      <path class="d-fill-w-stroke" d="M 38 64 C 38 77, 40 87, 43 87 C 45.5 87, 46.5 77, 46.5 62"/>
      <path class="d-fill-w-stroke" d="M 62 64 C 62 77, 60 87, 57 87 C 54.5 87, 53.5 77, 53.5 62"/>
      <path class="d-fill-w-stroke" d="M 50 48 C 42 44, 30 47, 27 55 C 25 63, 34 69, 43 66 C 47 65, 49 62, 50 60 C 51 62, 53 65, 57 66 C 66 69, 75 63, 73 55 C 70 47, 58 44, 50 48 Z"/>
    </glyph>

    <glyph id="square-face" name="Square Face" detail="Strictly on the grid">
      <rect class="d-fill-w-stroke" x="20" y="13" width="60" height="46" rx="9"/>
      <rect class="w-fill" x="32" y="25" width="8" height="8" rx="0"/>
      <rect class="w-fill" x="60" y="25" width="8" height="8" rx="0"/>
      <rect class="d-fill-w-stroke" x="35" y="56" width="11" height="32" rx="2"/>
      <rect class="d-fill-w-stroke" x="54" y="56" width="11" height="32" rx="2"/>
      <rect class="d-fill-w-stroke" x="22" y="44" width="56" height="19" rx="4"/>
    </glyph>

    <glyph id="triangle" name="Triangle" detail="Three sides, two tusks">
      <path class="d-fill-w-stroke" d="M 50 11 L 83 64 L 17 64 Z"/>
      <circle class="w-fill" cx="43" cy="39" r="3"/>
      <circle class="w-fill" cx="57" cy="39" r="3"/>
      <path class="w-fill" d="M 34 69 L 47 69 L 42 90 Z"/>
      <path class="w-fill" d="M 66 69 L 53 69 L 58 90 Z"/>
      <path class="w-stroke" d="M 33 53 L 42 48 L 50 54 L 58 48 L 67 53"/>
    </glyph>

    <glyph id="hexagon" name="Hexagon" detail="Package walrus">
      <path class="d-fill-w-stroke" d="M 50 10 L 84.6 30 L 84.6 70 L 50 90 L 15.4 70 L 15.4 30 Z"/>
      <circle class="w-fill" cx="39.1" cy="36.4" r="3"/>
      <circle class="w-fill" cx="60.9" cy="36.4" r="3"/>
      <path class="d-fill-w-thin" d="M 40.6 56.7 C 40.6 66.8, 42.2 74.6, 44.5 74.6 C 46.5 74.6, 47.3 66.8, 47.3 55.1"/>
      <path class="d-fill-w-thin" d="M 59.4 56.7 C 59.4 66.8, 57.8 74.6, 55.5 74.6 C 53.5 74.6, 52.7 66.8, 52.7 55.1"/>
      <path class="d-fill-w-thin" d="M 50 44.2 C 43.8 41.1, 34.4 43.4, 32.1 49.7 C 30.5 55.9, 37.5 60.6, 44.5 58.2 C 47.7 57.5, 49.2 55.1, 50 53.6 C 50.8 55.1, 52.3 57.5, 55.5 58.2 C 62.5 60.6, 69.5 55.9, 67.9 49.7 C 65.6 43.4, 56.2 41.1, 50 44.2 Z"/>
    </glyph>

    <glyph id="geometric" name="Geometric" detail="Half circle, two bars">
      <path class="w-fill" d="M 16 50 C 16 28, 31 13, 50 13 C 69 13, 84 28, 84 50 Z"/>
      <circle class="d-fill" cx="37" cy="36" r="4"/>
      <circle class="d-fill" cx="63" cy="36" r="4"/>
      <path class="w-fill" d="M 16 55 L 47 55 C 47 66, 40 72, 31.5 72 C 23 72, 16 66, 16 55 Z"/>
      <path class="w-fill" d="M 84 55 L 53 55 C 53 66, 60 72, 68.5 72 C 77 72, 84 66, 84 55 Z"/>
      <rect class="w-fill" x="39" y="72" width="8" height="17" rx="4"/>
      <rect class="w-fill" x="53" y="72" width="8" height="17" rx="4"/>
    </glyph>

    <glyph id="bauhaus" name="Bauhaus" detail="Form follows flipper">
      <path class="w-fill" d="M 14 47 C 14 27, 28 13, 47 13 L 47 47 Z"/>
      <path class="w-stroke" d="M 55 45 L 55 15 C 72 15, 84 27, 84 45 Z"/>
      <circle class="d-fill" cx="35" cy="35" r="4"/>
      <circle class="w-fill" cx="66" cy="34" r="4"/>
      <circle class="w-fill" cx="28" cy="63" r="12"/>
      <circle class="w-stroke" cx="72" cy="63" r="10"/>
      <rect class="w-fill" x="42.5" y="53" width="5.5" height="35" rx="0"/>
      <rect class="w-fill" x="52.5" y="53" width="5.5" height="35" rx="0"/>
    </glyph>

    <glyph id="dotty" name="Dotty" detail="Made of dots">
      <circle class="w-fill" cx="84" cy="50" r="3"/>
      <circle class="w-fill" cx="81.4" cy="36.2" r="3"/>
      <circle class="w-fill" cx="74" cy="24.5" r="3"/>
      <circle class="w-fill" cx="63" cy="16.7" r="3"/>
      <circle class="w-fill" cx="50" cy="14" r="3"/>
      <circle class="w-fill" cx="37" cy="16.7" r="3"/>
      <circle class="w-fill" cx="26" cy="24.5" r="3"/>
      <circle class="w-fill" cx="18.6" cy="36.2" r="3"/>
      <circle class="w-fill" cx="16" cy="50" r="3"/>
      <circle class="w-fill" cx="39" cy="38" r="4"/>
      <circle class="w-fill" cx="61" cy="38" r="4"/>
      <circle class="w-fill" cx="50" cy="52" r="3"/>
      <circle class="w-fill" cx="40" cy="50" r="3"/>
      <circle class="w-fill" cx="60" cy="50" r="3"/>
      <circle class="w-fill" cx="31" cy="56" r="3"/>
      <circle class="w-fill" cx="69" cy="56" r="3"/>
      <circle class="w-fill" cx="35" cy="64" r="3"/>
      <circle class="w-fill" cx="65" cy="64" r="3"/>
      <circle class="w-fill" cx="45" cy="62" r="3"/>
      <circle class="w-fill" cx="55" cy="62" r="3"/>
      <circle class="w-fill" cx="41" cy="72" r="2.6"/>
      <circle class="w-fill" cx="41" cy="80" r="2.6"/>
      <circle class="w-fill" cx="41" cy="88" r="2.6"/>
      <circle class="w-fill" cx="59" cy="72" r="2.6"/>
      <circle class="w-fill" cx="59" cy="80" r="2.6"/>
      <circle class="w-fill" cx="59" cy="88" r="2.6"/>
    </glyph>

    <glyph id="one-line" name="One Line" detail="Never lifts the pen">
      <path class="w-stroke" d="M 12 66 C 20 68, 24 62, 23 50 C 22 28, 34 15, 50 15 C 66 15, 78 28, 77 50 C 76 62, 70 66, 62 64 C 62 76, 60 87, 57 87 C 54 87, 53 74, 50 60 C 47 74, 46 87, 43 87 C 40 87, 38 76, 38 64 C 30 66, 27 58, 32 53 C 38 48, 46 50, 50 56 C 54 50, 62 48, 68 53"/>
      <circle class="w-fill" cx="38" cy="37" r="3.2"/>
      <circle class="w-fill" cx="62" cy="37" r="3.2"/>
    </glyph>

    <glyph id="emoticon" name="Emoticon" detail="Typed on a keyboard">
      <path class="w-stroke" d="M 23 24 C 8 38, 8 62, 23 76"/>
      <path class="w-stroke" d="M 77 24 C 92 38, 92 62, 77 76"/>
      <circle class="w-fill" cx="34" cy="42" r="4.5"/>
      <circle class="w-fill" cx="66" cy="42" r="4.5"/>
      <path class="w-stroke" d="M 38 54 L 44 68 L 50 56 L 56 68 L 62 54"/>
    </glyph>

    <glyph id="origami" name="Origami" detail="Folded paper">
      <path class="d-fill-w-thin" d="M 50 12 L 78 34 L 72 60 L 50 66 L 28 60 L 22 34 Z"/>
      <path class="w-thin" d="M 50 12 L 50 46"/>
      <path class="w-thin" d="M 22 34 L 50 46 L 78 34"/>
      <path class="w-thin" d="M 28 60 L 50 46 L 72 60"/>
      <path class="d-fill-w-thin" d="M 35 62 L 48 66 L 42 90 Z"/>
      <path class="d-fill-w-thin" d="M 65 62 L 52 66 L 58 90 Z"/>
      <path class="w-thin" d="M 41 64 L 42 88"/>
      <path class="w-thin" d="M 59 64 L 58 88"/>
      <circle class="w-fill" cx="39" cy="33" r="2.6"/>
      <circle class="w-fill" cx="61" cy="33" r="2.6"/>
    </glyph>
    """#
}
