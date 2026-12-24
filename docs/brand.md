# How Lyrbar looks

**The music brings the color.** Lyrbar itself is black, white, and gray, so any album
cover looks at home in it.

## Color

- While music plays, the blurred cover glows from the top of the player and fades into
  a quiet tint of the same color. This is the only gradient.
- One accent, taken from the cover, marks progress and whatever is switched on.
- Text is black or white. It never takes the accent.
- With no music there is no color. The icon is white on graphite, `#F7F7F8` on `#1E1E21`.

## Type

- [Funnel Display](https://github.com/Dicotype/Funnel) for lyrics, song titles, and
  headlines. Bold, set tight, never in capitals for effect.
- The system font for controls and small print.
- A line in a script Funnel Display lacks, such as Japanese or Cyrillic, is set in the
  system font as a whole.

## The bird

- Three bars with round ends on one floor: a head and a tail that together read as a
  sound meter. Its numbers live in
  [`LyrebirdArt.swift`](../Sources/lyrbar/LyrebirdArt.swift) and nowhere else.
- One flat color. No outlines, props, or effects.
- It appears when there is nothing to read: breaks, setup, and empty states.

## Motion

Things move because of the music or the pointer, never for decoration while you read.
With Reduce Motion, everything stands still.

## Pictures

- Show the app being used. Let it speak for itself: no captions about the design.
- The background is the blurred cover of the song that plays.
- Songs people know, at a moment where the lines differ. Show a few lines, not a verse.
- `scripts/make-icon.swift` draws the icon from the bird's numbers.
