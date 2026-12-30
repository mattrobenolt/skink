Output "docs/assets/skink-demo.gif"

Set Shell "bash"
Set FontFamily "JetBrains Mono"
Set FontSize 16
Set LineHeight 1.2
Set Width 1220
Set Height 700
Set Padding 24
Set Margin 14
Set MarginFill "#11111B"
Set BorderRadius 10
Set WindowBar Colorful
Set Framerate 24
Set TypingSpeed 40ms
Set Theme "Catppuccin Mocha"

Hide
Type "export PS1='$ ' && clear"
Enter
Sleep 200ms
Show

Sleep 350ms
Type "skink examples/demo.md"
Enter
Sleep 1900ms

# Scroll through the tables, alerts, and highlighted code.
Type " "
Sleep 1500ms
Type " "
Sleep 1600ms

# Search highlights every match and jumps between them.
Type "g"
Sleep 400ms
Type "/search"
Sleep 1000ms
Enter
Sleep 1100ms
Type "n"
Sleep 800ms
Escape
Sleep 450ms

# Outline navigation, then close the sidebar.
Type "g"
Sleep 400ms
Type "t"
Sleep 900ms
Type "j"
Sleep 250ms
Type "j"
Sleep 350ms
Enter
Sleep 1000ms
Type "t"
Sleep 900ms

# Tune the column width.
Type "<"
Sleep 900ms
Type "="
Sleep 700ms

# Help overlay and clean exit.
Type "?"
Sleep 1500ms
Escape
Sleep 450ms
Type "q"
Sleep 700ms
