extension MascotGlyphs {
  static let codeSheet = lineStyles + #"""

    <glyph id="prompt-eyes" name="Prompt" detail="Eyes like a shell prompt">
      <path class="d-fill-w-stroke" d="M 24 55 C 23 29, 33 17, 47 17 Q 50 11, 53 17 C 67 17, 77 29, 76 55"/>
      <path class="w-stroke" d="M 33 29 L 41 35 L 33 41"/>
      <path class="w-stroke" d="M 57 40 L 68 40"/>
      <path class="d-fill-w-stroke" d="M 38 64 C 38 77, 40 87, 43 87 C 45.5 87, 46.5 77, 46.5 62"/>
      <path class="d-fill-w-stroke" d="M 62 64 C 62 77, 60 87, 57 87 C 54.5 87, 53.5 77, 53.5 62"/>
      <path class="d-fill-w-stroke" d="M 50 48 C 42 44, 30 47, 27 55 C 25 63, 34 69, 43 66 C 47 65, 49 62, 50 60 C 51 62, 53 65, 57 66 C 66 69, 75 63, 73 55 C 70 47, 58 44, 50 48 Z"/>
    </glyph>

    <glyph id="robot" name="Robot" detail="Fully autonomous">
      <path class="w-stroke" d="M 50 24 L 50 15"/>
      <circle class="w-fill" cx="50" cy="12" r="4"/>
      <rect class="w-fill" x="15" y="36" width="7" height="14" rx="3"/>
      <rect class="w-fill" x="78" y="36" width="7" height="14" rx="3"/>
      <rect class="d-fill-w-stroke" x="24" y="24" width="52" height="40" rx="9"/>
      <rect class="w-fill" x="33" y="34" width="9" height="9" rx="2"/>
      <rect class="w-fill" x="58" y="34" width="9" height="9" rx="2"/>
      <path class="d-fill-w-stroke" d="M 37 62 L 37 84 Q 37 87, 40 87 L 43 87 Q 46 87, 46 84 L 46 62"/>
      <path class="d-fill-w-stroke" d="M 63 62 L 63 84 Q 63 87, 60 87 L 57 87 Q 54 87, 54 84 L 54 62"/>
      <rect class="d-fill-w-stroke" x="28" y="50" width="44" height="16" rx="8"/>
      <path class="w-thin" d="M 43 54 L 43 62"/>
      <path class="w-thin" d="M 50 54 L 50 62"/>
      <path class="w-thin" d="M 57 54 L 57 62"/>
    </glyph>

    <glyph id="curly-braces" name="Curly Braces" detail="Walrus in scope">
      <path class="d-fill-w-thin" d="M 32.8 49 C 32.2 31.9, 38.8 23.9, 48 23.9 Q 50 20, 52 23.9 C 61.2 23.9, 67.8 31.9, 67.2 49"/>
      <circle class="w-fill" cx="40.8" cy="37.8" r="2.5"/>
      <circle class="w-fill" cx="59.2" cy="37.8" r="2.5"/>
      <path class="d-fill-w-thin" d="M 42.1 55 C 42.1 63.5, 43.4 70.1, 45.4 70.1 C 47 70.1, 47.7 63.5, 47.7 53.6"/>
      <path class="d-fill-w-thin" d="M 57.9 55 C 57.9 63.5, 56.6 70.1, 54.6 70.1 C 53 70.1, 52.3 63.5, 52.3 53.6"/>
      <path class="d-fill-w-thin" d="M 50 44.4 C 44.7 41.8, 36.8 43.7, 34.8 49 C 33.5 54.3, 39.4 58.3, 45.4 56.3 C 48 55.6, 49.3 53.6, 50 52.3 C 50.7 53.6, 52 55.6, 54.6 56.3 C 60.6 58.3, 66.5 54.3, 65.2 49 C 63.2 43.7, 55.3 41.8, 50 44.4 Z"/>
      <path class="w-stroke" d="M 24 17 C 15 17, 17 27, 17 36 C 17 45, 15 49, 10 50 C 15 51, 17 55, 17 64 C 17 73, 15 83, 24 83"/>
      <path class="w-stroke" d="M 76 17 C 85 17, 83 27, 83 36 C 83 45, 85 49, 90 50 C 85 51, 83 55, 83 64 C 83 73, 85 83, 76 83"/>
    </glyph>

    <glyph id="chat-bubble" name="Chat Bubble" detail="Talks back">
      <path class="d-fill-w-stroke" d="M 38 64 C 38 77, 40 87, 43 87 C 45.5 87, 46.5 77, 46.5 62"/>
      <path class="d-fill-w-stroke" d="M 62 64 C 62 77, 60 87, 57 87 C 54.5 87, 53.5 77, 53.5 62"/>
      <path class="d-fill-w-stroke" d="M 28 15 L 72 15 C 80 15, 85 20, 85 28 L 85 54 C 85 62, 80 67, 72 67 L 28 67 C 20 67, 15 62, 15 54 L 15 28 C 15 20, 20 15, 28 15 Z"/>
      <path class="d-fill-w-stroke" d="M 38 64 C 38 77, 40 87, 43 87 C 45.5 87, 46.5 77, 46.5 62"/>
      <path class="d-fill-w-stroke" d="M 62 64 C 62 77, 60 87, 57 87 C 54.5 87, 53.5 77, 53.5 62"/>
      <circle class="w-fill" cx="36" cy="33" r="3.2"/>
      <circle class="w-fill" cx="64" cy="33" r="3.2"/>
      <path class="d-fill-w-stroke" d="M 50 46 C 42 42, 30 45, 27 53 C 25 61, 34 67, 43 64 C 47 63, 49 60, 50 58 C 51 60, 53 63, 57 64 C 66 67, 75 61, 73 53 C 70 45, 58 42, 50 46 Z"/>
    </glyph>

    <glyph id="laptop" name="Laptop" detail="Heads down">
      <path class="d-fill-w-stroke" d="M 26.1 51.6 C 25.2 27.7, 34.4 16.6, 47.2 16.6 Q 50 11.1, 52.8 16.6 C 65.6 16.6, 74.8 27.7, 73.9 51.6"/>
      <circle class="w-fill" cx="37.1" cy="36" r="2.9"/>
      <circle class="w-fill" cx="62.9" cy="36" r="2.9"/>
      <rect class="d-fill-w-stroke" x="21" y="50" width="58" height="34" rx="4"/>
      <path class="d-fill-w-stroke" d="M 40.4 59.2 C 40.4 69.6, 42 77.6, 44.4 77.6 C 46.4 77.6, 47.2 69.6, 47.2 57.6"/>
      <path class="d-fill-w-stroke" d="M 59.6 59.2 C 59.6 69.6, 58 77.6, 55.6 77.6 C 53.6 77.6, 52.8 69.6, 52.8 57.6"/>
      <path class="d-fill-w-stroke" d="M 50 46.4 C 43.6 43.2, 34 45.6, 31.6 52 C 30 58.4, 37.2 63.2, 44.4 60.8 C 47.6 60, 49.2 57.6, 50 56 C 50.8 57.6, 52.4 60, 55.6 60.8 C 62.8 63.2, 70 58.4, 68.4 52 C 66 45.6, 56.4 43.2, 50 46.4 Z"/>
      <rect class="w-fill" x="11" y="82" width="78" height="6" rx="3"/>
    </glyph>

    <glyph id="coffee-mug" name="Coffee Mug" detail="Runs on caffeine">
      <path class="w-stroke" d="M 70 42 C 86 38, 88 68, 69 68"/>
      <path class="d-fill-w-stroke" d="M 20 33 L 72 33 L 70 78 C 70 84, 66 87, 61 87 L 31 87 C 26 87, 22 84, 22 78 Z"/>
      <circle class="w-fill" cx="36.8" cy="46.8" r="2.5"/>
      <circle class="w-fill" cx="55.2" cy="46.8" r="2.5"/>
      <path class="d-fill-w-thin" d="M 38.1 64 C 38.1 72.5, 39.4 79.1, 41.4 79.1 C 43 79.1, 43.7 72.5, 43.7 62.6"/>
      <path class="d-fill-w-thin" d="M 53.9 64 C 53.9 72.5, 52.6 79.1, 50.6 79.1 C 49 79.1, 48.3 72.5, 48.3 62.6"/>
      <path class="d-fill-w-thin" d="M 46 53.4 C 40.7 50.8, 32.8 52.7, 30.8 58 C 29.5 63.3, 35.4 67.3, 41.4 65.3 C 44 64.6, 45.3 62.6, 46 61.3 C 46.7 62.6, 48 64.6, 50.6 65.3 C 56.6 67.3, 62.5 63.3, 61.2 58 C 59.2 52.7, 51.3 50.8, 46 53.4 Z"/>
      <path class="w-thin" d="M 36 25 C 31 20, 40 17, 36 11"/>
      <path class="w-thin" d="M 54 25 C 49 20, 58 17, 54 11"/>
    </glyph>

    <glyph id="split-panes" name="Split Panes" detail="Agents side by side">
      <rect class="d-fill-w-stroke" x="9" y="17" width="82" height="66" rx="9"/>
      <path class="w-stroke" d="M 50 17 L 50 83"/>
      <circle class="w-fill" cx="22.5" cy="42" r="1.9"/>
      <circle class="w-fill" cx="36.5" cy="42" r="1.9"/>
      <path class="d-fill-w-thin" d="M 23.5 55 C 23.5 61.5, 24.5 66.5, 26 66.5 C 27.2 66.5, 27.8 61.5, 27.8 54"/>
      <path class="d-fill-w-thin" d="M 35.5 55 C 35.5 61.5, 34.5 66.5, 33 66.5 C 31.8 66.5, 31.2 61.5, 31.2 54"/>
      <path class="d-fill-w-thin" d="M 29.5 47 C 25.5 45, 19.5 46.5, 18 50.5 C 17 54.5, 21.5 57.5, 26 56 C 28 55.5, 29 54, 29.5 53 C 30 54, 31 55.5, 33 56 C 37.5 57.5, 42 54.5, 41 50.5 C 39.5 46.5, 33.5 45, 29.5 47 Z"/>
      <circle class="w-fill" cx="63.5" cy="42" r="1.9"/>
      <circle class="w-fill" cx="77.5" cy="42" r="1.9"/>
      <path class="d-fill-w-thin" d="M 64.5 55 C 64.5 61.5, 65.5 66.5, 67 66.5 C 68.2 66.5, 68.8 61.5, 68.8 54"/>
      <path class="d-fill-w-thin" d="M 76.5 55 C 76.5 61.5, 75.5 66.5, 74 66.5 C 72.8 66.5, 72.2 61.5, 72.2 54"/>
      <path class="d-fill-w-thin" d="M 70.5 47 C 66.5 45, 60.5 46.5, 59 50.5 C 58 54.5, 62.5 57.5, 67 56 C 69 55.5, 70 54, 70.5 53 C 71 54, 72 55.5, 74 56 C 78.5 57.5, 83 54.5, 82 50.5 C 80.5 46.5, 74.5 45, 70.5 47 Z"/>
    </glyph>

    <glyph id="the-herd" name="The Herd" detail="Three at once">
      <path class="d-fill-w-stroke" d="M 10.4 46 C 9.8 30.4, 15.8 23.2, 24.2 23.2 Q 26 19.6, 27.8 23.2 C 36.2 23.2, 42.2 30.4, 41.6 46"/>
      <circle class="w-fill" cx="17.6" cy="35.8" r="1.9"/>
      <circle class="w-fill" cx="34.4" cy="35.8" r="1.9"/>
      <path class="d-fill-w-stroke" d="M 26 41.8 C 21.2 39.4, 14 41.2, 12.2 46 C 11 50.8, 16.4 54.4, 21.8 52.6 C 24.2 52, 25.4 50.2, 26 49 C 26.6 50.2, 27.8 52, 30.2 52.6 C 35.6 54.4, 41 50.8, 39.8 46 C 38 41.2, 30.8 39.4, 26 41.8 Z"/>
      <path class="d-fill-w-stroke" d="M 58.4 46 C 57.8 30.4, 63.8 23.2, 72.2 23.2 Q 74 19.6, 75.8 23.2 C 84.2 23.2, 90.2 30.4, 89.6 46"/>
      <circle class="w-fill" cx="65.6" cy="35.8" r="1.9"/>
      <circle class="w-fill" cx="82.4" cy="35.8" r="1.9"/>
      <path class="d-fill-w-stroke" d="M 74 41.8 C 69.2 39.4, 62 41.2, 60.2 46 C 59 50.8, 64.4 54.4, 69.8 52.6 C 72.2 52, 73.4 50.2, 74 49 C 74.6 50.2, 75.8 52, 78.2 52.6 C 83.6 54.4, 89 50.8, 87.8 46 C 86 41.2, 78.8 39.4, 74 41.8 Z"/>
      <path class="d-fill" d="M 26.3 63.4 C 25.6 37.5, 35.2 27.1, 50 25.7 C 64.8 27.1, 74.4 37.5, 73.7 63.4 L 72.2 73.8 L 27.8 73.8 Z"/>
      <path class="d-fill-w-stroke" d="M 30.8 59.7 C 30 40.5, 37.4 31.6, 47.8 31.6 Q 50 27.1, 52.2 31.6 C 62.6 31.6, 70 40.5, 69.2 59.7"/>
      <circle class="w-fill" cx="39.6" cy="47.1" r="2.4"/>
      <circle class="w-fill" cx="60.4" cy="47.1" r="2.4"/>
      <path class="d-fill-w-stroke" d="M 41.1 66.4 C 41.1 76, 42.6 83.4, 44.8 83.4 C 46.7 83.4, 47.4 76, 47.4 64.9"/>
      <path class="d-fill-w-stroke" d="M 58.9 66.4 C 58.9 76, 57.4 83.4, 55.2 83.4 C 53.3 83.4, 52.6 76, 52.6 64.9"/>
      <path class="d-fill-w-stroke" d="M 50 54.5 C 44.1 51.6, 35.2 53.8, 33 59.7 C 31.5 65.6, 38.2 70.1, 44.8 67.8 C 47.8 67.1, 49.3 64.9, 50 63.4 C 50.7 64.9, 52.2 67.1, 55.2 67.8 C 61.8 70.1, 68.5 65.6, 67 59.7 C 64.8 53.8, 55.9 51.6, 50 54.5 Z"/>
    </glyph>

    <glyph id="git-tusks" name="Git Tusks" detail="Branches and merges">
      <path class="d-fill-w-stroke" d="M 26.1 47.6 C 25.2 23.7, 34.4 12.6, 47.2 12.6 Q 50 7.1, 52.8 12.6 C 65.6 12.6, 74.8 23.7, 73.9 47.6"/>
      <circle class="w-fill" cx="37.1" cy="32" r="2.9"/>
      <circle class="w-fill" cx="62.9" cy="32" r="2.9"/>
      <path class="w-stroke" d="M 41 54 L 41 82"/>
      <path class="w-stroke" d="M 61 66 C 61 78, 41 72, 41 82"/>
      <path class="w-stroke" d="M 61 54 L 61 66"/>
      <circle class="d-fill-w-stroke" cx="41" cy="85" r="5"/>
      <circle class="d-fill-w-stroke" cx="61" cy="68" r="5"/>
      <path class="d-fill-w-stroke" d="M 50 41.2 C 42.6 37.5, 31.6 40.2, 28.8 47.6 C 27 55, 35.3 60.5, 43.6 57.7 C 47.2 56.8, 49.1 54, 50 52.2 C 50.9 54, 52.8 56.8, 56.4 57.7 C 64.7 60.5, 73 55, 71.2 47.6 C 68.4 40.2, 57.4 37.5, 50 41.2 Z"/>
    </glyph>

    <glyph id="terminal-window" name="Terminal" detail="Lives in the shell">
      <rect class="d-fill-w-stroke" x="12" y="16" width="76" height="68" rx="9"/>
      <path class="w-stroke" d="M 12 31 L 88 31"/>
      <circle class="w-fill" cx="21" cy="23.5" r="2.4"/>
      <circle class="w-fill" cx="29" cy="23.5" r="2.4"/>
      <circle class="w-fill" cx="37" cy="23.5" r="2.4"/>
      <path class="d-fill-w-thin" d="M 42.6 65.7 C 42.6 73.8, 43.8 80, 45.7 80 C 47.2 80, 47.8 73.8, 47.8 64.5"/>
      <path class="d-fill-w-thin" d="M 57.4 65.7 C 57.4 73.8, 56.2 80, 54.3 80 C 52.8 80, 52.2 73.8, 52.2 64.5"/>
      <path class="d-fill-w-thin" d="M 50 55.8 C 45 53.3, 37.6 55.2, 35.7 60.1 C 34.5 65.1, 40.1 68.8, 45.7 67 C 48.1 66.3, 49.4 64.5, 50 63.2 C 50.6 64.5, 51.9 66.3, 54.3 67 C 59.9 68.8, 65.5 65.1, 64.3 60.1 C 62.4 55.2, 55 53.3, 50 55.8 Z"/>
      <path class="w-thin" d="M 37 38 L 42 42.5 L 37 47"/>
      <path class="w-thin" d="M 56 46 L 64 46"/>
    </glyph>

    <glyph id="bug-hunter" name="Bug Hunter" detail="Under the magnifying glass">
      <path class="w-fill" d="M 64 70 L 70 64 L 90 83 L 83 90 Z"/>
      <circle class="d-fill-w-stroke" cx="43" cy="43" r="32"/>
      <path class="d-fill-w-thin" d="M 25.3 44 C 24.6 26.3, 31.4 18.1, 41 18.1 Q 43 14, 45 18.1 C 54.6 18.1, 61.4 26.3, 60.7 44"/>
      <circle class="w-fill" cx="33.5" cy="32.4" r="2.6"/>
      <circle class="w-fill" cx="52.5" cy="32.4" r="2.6"/>
      <path class="d-fill-w-thin" d="M 34.8 50.1 C 34.8 58.9, 36.2 65.7, 38.2 65.7 C 39.9 65.7, 40.6 58.9, 40.6 48.7"/>
      <path class="d-fill-w-thin" d="M 51.2 50.1 C 51.2 58.9, 49.8 65.7, 47.8 65.7 C 46.1 65.7, 45.4 58.9, 45.4 48.7"/>
      <path class="d-fill-w-thin" d="M 43 39.2 C 37.6 36.5, 29.4 38.5, 27.4 44 C 26 49.4, 32.1 53.5, 38.2 51.4 C 41 50.8, 42.3 48.7, 43 47.4 C 43.7 48.7, 45 50.8, 47.8 51.4 C 53.9 53.5, 60 49.4, 58.6 44 C 56.6 38.5, 48.4 36.5, 43 39.2 Z"/>
    </glyph>

    <glyph id="bright-idea" name="Bright Idea" detail="Light bulb moment">
      <path class="d-fill-w-stroke" d="M 36 68 C 36 60, 23 54, 23 38 C 23 22, 35 12, 50 12 C 65 12, 77 22, 77 38 C 77 54, 64 60, 64 68 Z"/>
      <circle class="w-fill" cx="41.3" cy="30.6" r="2.4"/>
      <circle class="w-fill" cx="58.7" cy="30.6" r="2.4"/>
      <path class="d-fill-w-thin" d="M 42.6 46.7 C 42.6 54.8, 43.8 61, 45.7 61 C 47.2 61, 47.8 54.8, 47.8 45.5"/>
      <path class="d-fill-w-thin" d="M 57.4 46.7 C 57.4 54.8, 56.2 61, 54.3 61 C 52.8 61, 52.2 54.8, 52.2 45.5"/>
      <path class="d-fill-w-thin" d="M 50 36.8 C 45 34.3, 37.6 36.2, 35.7 41.1 C 34.5 46.1, 40.1 49.8, 45.7 48 C 48.1 47.3, 49.4 45.5, 50 44.2 C 50.6 45.5, 51.9 47.3, 54.3 48 C 59.9 49.8, 65.5 46.1, 64.3 41.1 C 62.4 36.2, 55 34.3, 50 36.8 Z"/>
      <rect class="d-fill-w-stroke" x="36" y="68" width="28" height="8" rx="3"/>
      <rect class="d-fill-w-stroke" x="40" y="76" width="20" height="8" rx="4"/>
      <path class="w-thin" d="M 11 22 L 16 25"/>
      <path class="w-thin" d="M 9 40 L 15 40"/>
      <path class="w-thin" d="M 89 22 L 84 25"/>
      <path class="w-thin" d="M 91 40 L 85 40"/>
    </glyph>

    <glyph id="rocket" name="Rocket" detail="Ship it">
      <path class="d-fill-w-stroke" d="M 31 54 C 22 58, 19 67, 20 76 L 34 70 Z"/>
      <path class="d-fill-w-stroke" d="M 69 54 C 78 58, 81 67, 80 76 L 66 70 Z"/>
      <path class="d-fill-w-stroke" d="M 50 8 C 65 18, 71 34, 70 50 C 70 60, 67 68, 64 73 L 36 73 C 33 68, 30 60, 30 50 C 29 34, 35 18, 50 8 Z"/>
      <circle class="w-fill" cx="41.9" cy="36.4" r="2.2"/>
      <circle class="w-fill" cx="58.1" cy="36.4" r="2.2"/>
      <path class="d-fill-w-thin" d="M 43 51.5 C 43 59, 44.2 64.8, 45.9 64.8 C 47.4 64.8, 48 59, 48 50.3"/>
      <path class="d-fill-w-thin" d="M 57 51.5 C 57 59, 55.8 64.8, 54.1 64.8 C 52.6 64.8, 52 59, 52 50.3"/>
      <path class="d-fill-w-thin" d="M 50 42.2 C 45.4 39.9, 38.4 41.6, 36.7 46.3 C 35.5 50.9, 40.7 54.4, 45.9 52.6 C 48.3 52.1, 49.4 50.3, 50 49.2 C 50.6 50.3, 51.7 52.1, 54.1 52.6 C 59.3 54.4, 64.5 50.9, 63.3 46.3 C 61.6 41.6, 54.6 39.9, 50 42.2 Z"/>
      <path class="w-fill" d="M 40 78 L 48 78 C 48 84, 46 89, 44 91 C 41 88, 40 84, 40 78 Z"/>
      <path class="w-fill" d="M 60 78 L 52 78 C 52 84, 54 89, 56 91 C 59 88, 60 84, 60 78 Z"/>
    </glyph>

    <glyph id="microchip" name="Microchip" detail="Silicon inside">
      <path class="w-stroke" d="M 35 12 L 35 88"/>
      <path class="w-stroke" d="M 50 12 L 50 88"/>
      <path class="w-stroke" d="M 65 12 L 65 88"/>
      <path class="w-stroke" d="M 12 35 L 88 35"/>
      <path class="w-stroke" d="M 12 50 L 88 50"/>
      <path class="w-stroke" d="M 12 65 L 88 65"/>
      <rect class="d-fill-w-stroke" x="22" y="22" width="56" height="56" rx="8"/>
      <circle class="w-fill" cx="40.5" cy="38.4" r="2.6"/>
      <circle class="w-fill" cx="59.5" cy="38.4" r="2.6"/>
      <path class="d-fill-w-thin" d="M 41.8 56.1 C 41.8 64.9, 43.2 71.7, 45.2 71.7 C 46.9 71.7, 47.6 64.9, 47.6 54.7"/>
      <path class="d-fill-w-thin" d="M 58.2 56.1 C 58.2 64.9, 56.8 71.7, 54.8 71.7 C 53.1 71.7, 52.4 64.9, 52.4 54.7"/>
      <path class="d-fill-w-thin" d="M 50 45.2 C 44.6 42.5, 36.4 44.5, 34.4 50 C 33 55.4, 39.1 59.5, 45.2 57.4 C 48 56.8, 49.3 54.7, 50 53.4 C 50.7 54.7, 52 56.8, 54.8 57.4 C 60.9 59.5, 67 55.4, 65.6 50 C 63.6 44.5, 55.4 42.5, 50 45.2 Z"/>
    </glyph>

    <glyph id="cogwheel" name="Cogwheel" detail="Keeps things turning">
      <path class="d-fill-w-stroke" d="M 44.4 18.5 L 45.6 10.2 L 54.4 10.2 L 55.6 18.5 L 66 22.3 L 72.2 16.7 L 78.9 22.4 L 74.5 29.5 L 80.1 39 L 88.4 38.8 L 89.9 47.4 L 82 50 L 80.1 60.9 L 86.6 66.1 L 82.2 73.7 L 74.5 70.6 L 66 77.7 L 67.7 85.9 L 59.5 88.9 L 55.5 81.5 L 44.5 81.5 L 40.5 88.9 L 32.3 85.9 L 34 77.7 L 25.5 70.6 L 17.8 73.7 L 13.4 66.1 L 19.9 60.9 L 18 50 L 10.1 47.4 L 11.6 38.8 L 19.9 39 L 25.5 29.5 L 21.1 22.4 L 27.8 16.7 L 34 22.3 Z"/>
      <circle class="w-fill" cx="40.5" cy="38.4" r="2.6"/>
      <circle class="w-fill" cx="59.5" cy="38.4" r="2.6"/>
      <path class="d-fill-w-thin" d="M 41.8 56.1 C 41.8 64.9, 43.2 71.7, 45.2 71.7 C 46.9 71.7, 47.6 64.9, 47.6 54.7"/>
      <path class="d-fill-w-thin" d="M 58.2 56.1 C 58.2 64.9, 56.8 71.7, 54.8 71.7 C 53.1 71.7, 52.4 64.9, 52.4 54.7"/>
      <path class="d-fill-w-thin" d="M 50 45.2 C 44.6 42.5, 36.4 44.5, 34.4 50 C 33 55.4, 39.1 59.5, 45.2 57.4 C 48 56.8, 49.3 54.7, 50 53.4 C 50.7 54.7, 52 56.8, 54.8 57.4 C 60.9 59.5, 67 55.4, 65.6 50 C 63.6 44.5, 55.4 42.5, 50 45.2 Z"/>
    </glyph>

    <glyph id="command-key" name="Command Key" detail="Best with a shortcut">
      <rect class="d-fill-w-stroke" x="14" y="14" width="72" height="72" rx="16"/>
      <circle class="w-fill" cx="39.9" cy="33.6" r="2.7"/>
      <circle class="w-fill" cx="60.1" cy="33.6" r="2.7"/>
      <path class="d-fill-w-thin" d="M 41.4 52.3 C 41.4 61.7, 42.8 68.9, 45 68.9 C 46.8 68.9, 47.5 61.7, 47.5 50.9"/>
      <path class="d-fill-w-thin" d="M 58.6 52.3 C 58.6 61.7, 57.2 68.9, 55 68.9 C 53.2 68.9, 52.5 61.7, 52.5 50.9"/>
      <path class="d-fill-w-thin" d="M 50 40.8 C 44.2 37.9, 35.6 40.1, 33.4 45.8 C 32 51.6, 38.5 55.9, 45 53.8 C 47.8 53, 49.3 50.9, 50 49.4 C 50.7 50.9, 52.2 53, 55 53.8 C 61.5 55.9, 68 51.6, 66.6 45.8 C 64.4 40.1, 55.8 37.9, 50 40.8 Z"/>
      <path class="w-thin" d="M 24 27 L 24 24 L 27 24"/>
      <rect class="w-fill" x="62" y="74" width="14" height="4" rx="2"/>
    </glyph>

    <glyph id="cloud-agent" name="Cloud Agent" detail="Running somewhere else">
      <path class="d-fill-w-stroke" d="M 28 68 C 10 68, 7 47, 22 43 C 20 26, 36 17, 47 24 C 56 12, 76 18, 75 36 C 92 36, 93 68, 74 68 Z"/>
      <path class="d-fill-w-stroke" d="M 40.2 68.5 C 40.2 79.1, 41.8 87.3, 44.3 87.3 C 46.3 87.3, 47.1 79.1, 47.1 66.8"/>
      <path class="d-fill-w-stroke" d="M 59.8 68.5 C 59.8 79.1, 58.2 87.3, 55.7 87.3 C 53.7 87.3, 52.9 79.1, 52.9 66.8"/>
      <path class="d-fill-w-stroke" d="M 50 55.4 C 43.4 52.1, 33.6 54.5, 31.1 61.1 C 29.5 67.7, 36.9 72.6, 44.3 70.1 C 47.5 69.3, 49.2 66.8, 50 65.2 C 50.8 66.8, 52.5 69.3, 55.7 70.1 C 63.1 72.6, 70.5 67.7, 68.9 61.1 C 66.4 54.5, 56.6 52.1, 50 55.4 Z"/>
      <circle class="w-fill" cx="38" cy="43" r="3"/>
      <circle class="w-fill" cx="62" cy="43" r="3"/>
    </glyph>

    <glyph id="battery" name="Fully Charged" detail="Plenty of tokens left">
      <rect class="w-fill" x="41" y="9" width="18" height="8" rx="3"/>
      <rect class="d-fill-w-stroke" x="24" y="16" width="52" height="72" rx="10"/>
      <circle class="w-fill" cx="39.4" cy="30.8" r="2.9"/>
      <circle class="w-fill" cx="60.6" cy="30.8" r="2.9"/>
      <path class="d-fill-w-thin" d="M 40.9 50.6 C 40.9 60.4, 42.4 68, 44.7 68 C 46.6 68, 47.3 60.4, 47.3 49"/>
      <path class="d-fill-w-thin" d="M 59.1 50.6 C 59.1 60.4, 57.6 68, 55.3 68 C 53.4 68, 52.7 60.4, 52.7 49"/>
      <path class="d-fill-w-thin" d="M 50 38.4 C 43.9 35.4, 34.8 37.6, 32.5 43.7 C 31 49.8, 37.8 54.4, 44.7 52.1 C 47.7 51.3, 49.2 49, 50 47.5 C 50.8 49, 52.3 51.3, 55.3 52.1 C 62.2 54.4, 69 49.8, 67.5 43.7 C 65.2 37.6, 56.1 35.4, 50 38.4 Z"/>
      <rect class="w-fill" x="31" y="76" width="38" height="6" rx="2"/>
    </glyph>
    """#
}
