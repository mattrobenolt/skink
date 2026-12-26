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

Sleep 400ms
Type "skink examples/kitchen-sink.md"
Enter
Sleep 1800ms

Type "j"
Sleep 150ms
Type "j"
Sleep 150ms
Type " "
Sleep 1400ms

Type "/table"
Sleep 500ms
Enter
Sleep 1600ms
Escape
Sleep 500ms

Type "t"
Sleep 1500ms
Type "t"
Sleep 400ms

Type "G"
Sleep 1200ms
Type "?"
Sleep 1400ms
Type "x"
Sleep 500ms
Type "q"
Sleep 400ms
