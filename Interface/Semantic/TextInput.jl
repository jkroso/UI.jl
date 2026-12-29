@use "github.com/jkroso/Prospects.jl" @def @property
@use "github.com/jkroso/MiniFB.jl/skia" SkiaFont rectangle line font_metrics text text_offsets
@use "github.com/jkroso/MiniFB.jl" Window Keys KeyPress MouseMove Typed onkey onmouse ontype int set_ime_rect!
@use "github.com/jkroso/Font.jl" Font ["units" pt px]
@use "github.com/jkroso/Units.jl" Length
@use "../Geometric"...
@use "../Specific"... text_width font
@use "../abstract" SemanticUI WrapMode describe inputs integrate window_of focus theme scale handled sized tabstop tabbed! paint_key
@use "../draw" draw cursor rect clipboard clipboard! with_clip redraw_in!
@use "../fonts" skia_font
@use Colors: @colorant_str, Colorant, RGBA
@use GeometryBasics: Vec2
@use Unicode: graphemes

"One change to a field's text: the text before and after it, where its caret was, and when it was last added to"
struct TypedChange
  before::String
  after::String
  caret_before::Int
  caret_after::Int
  at::Float64
  by::Int          # how many characters longer it made the text: 1 for a letter, -1 for a Backspace
end

"The changes that Cmd-Z takes back, and the ones it took back, which Cmd-Shift-Z makes again. The newest is last in both."
struct Typing
  done::Vector{TypedChange}
  undone::Vector{TypedChange}
end
Typing() = Typing(TypedChange[], TypedChange[])

"How long a pause ends a run of typing, in seconds"
const TYPING_PAUSE = 1.0
"How many changes a field keeps"
const TYPING_KEPT = 200

"""
Change the text of `field` with `f`, and keep the change for Cmd-Z. `field` is
any node with a `text`, a `cursor`, an `anchor` and a `typed::Typing`.
"""
change!(f, field) = begin
  before, caret = field.text, max(field.cursor, field.anchor)
  f()
  after = field.text
  after == before && return nothing
  (; done, undone) = field.typed
  empty!(undone)
  by = length(after) - length(before)
  last = isempty(done) ? nothing : done[end]
  # Letters typed one after another are one change, and so are Backspaces
  if last !== nothing && last.after == before && last.by == by && abs(by) == 1 && time() - last.at < TYPING_PAUSE
    done[end] = TypedChange(last.before, after, last.caret_before, field.cursor, time(), by)
  else
    push!(done, TypedChange(before, after, caret, field.cursor, time(), by))
    length(done) > TYPING_KEPT && popfirst!(done)
  end
  nothing
end

"Forget the typing in `field`, because the app has saved it: from now Cmd-Z is for the nodes above"
forget_typing!(field) = (empty!(field.typed.done); empty!(field.typed.undone); nothing)

"""
Take back the last change typed in `field`, or with `again` make the last one
taken back again. False when there's none. Text that the app has put in the
field since isn't typing, so the changes before it are forgotten.
"""
undo_typing!(field; again=false) = begin
  from, to = again ? (field.typed.undone, field.typed.done) : (field.typed.done, field.typed.undone)
  isempty(from) && return false
  c = from[end]
  (again ? c.before : c.after) == field.text || (forget_typing!(field); return false)
  push!(to, pop!(from))
  field.text = again ? c.after : c.before
  field.cursor = field.anchor = again ? c.caret_after : c.caret_before
  field.last_action = time()
  true
end

"""
A field for one line of text. It takes the characters the keyboard types, so it
works with any keyboard layout. Left, Right, Home and End move the caret, and
Shift selects with them. Option moves a word at a time, and Cmd goes to an end
of the line. Cmd-A selects everything, and Cmd-C, Cmd-X and Cmd-V copy, cut and
paste. A double click selects a word. Text that's longer than the field moves
sideways to keep the caret in view. Cmd-Z takes back what was typed, a run of
typing at a time, and Cmd-Shift-Z puts it back. When there's no typing to take
back, the key goes on up to the nodes above, which may have an undo of their
own. An app that has saved the text calls `forget_typing!(input)`.

`pressed(input, key, window)` is told of each key pressed in it, before the
field acts on it. It returns `handled` to take the key, as a field of a number
does with Up and Down.

Its text can have more than one colour, as code has: `colours(text)` gives
the colour of each piece of the text, from the first character, as pairs of
how many characters the piece has and its colour. A colour of `nothing` is the
field's own. For example `t -> [3 => colorant"red", length(t) - 3 => nothing]`.

`integrate(input)` is the text that's in it.
"""
@def mutable struct TextInput <: SemanticUI
  text::String = ""
  cursor::Int = 0         # 0-based: 0=before first char, n=after nth char
  anchor::Int = 0         # selection anchor; equals cursor when no selection
  last_action::Float64 = time()
  # config
  font_family::Union{String,Nothing} = nothing   # `nothing` uses the theme's family, like the labels around it
  font_size::Length = 14pt   # in points, or in pixels to be the same number of pixels on every screen
  placeholder::String = "Type here..."
  hidden::Bool = false    # each character shows as a dot, as for a password. Its text can't be copied or cut.
  color::Union{Colorant,Nothing} = nothing               # the typed text and the caret. `nothing` uses the theme's text
  placeholder_color::Union{Colorant,Nothing} = nothing   # `nothing` uses the theme's dim
  # `look(input, text)` returns the geometry around `text`, which shows what's
  # typed. Leave it as `nothing` for the standard bordered box.
  look::Any = nothing
  pure_look::Bool = false     # true when `look(input, text)` depends only on `text` and `input`'s own fields
  colours::Any = nothing      # gives the colour of each piece of the text, or `nothing` for text of one colour
  scroll::px = 0px            # how far the text has moved left, to keep the caret in view
  last_click::Float64 = 0.0   # when it was last clicked, to tell a double click
  picked_word::Bool = false   # the last click was a double click, which selected a word
  pressed::Any = nothing      # told of each key before the field acts on it: (input, key, window). `handled` takes it
  typed::Typing = Typing()    # what Cmd-Z takes back
end

"The colour of the typed text and the caret"
ink(input::TextInput) = something(input.color, theme(input).text)

"The size its text is drawn at: `font_size` when the theme's text has its usual size, and bigger or smaller with the theme"
text_size(input::TextInput) = sized(input.font_size, theme(input))

"The font family of its text"
family(input::TextInput) = something(input.font_family, theme(input).family)

"The Skia font that measures and draws its text"
font(input::TextInput) = skia_font(family(input), text_size(input))

"The text as it shows: a dot for each character when the field is `hidden`"
shown(input::TextInput) = input.hidden ? "•" ^ length(input.text) : input.text

"True when its text has the colours that `colours` gives, which `draw` paints over its layout"
coloured(input::TextInput) = input.colours !== nothing && !input.hidden && !isempty(input.text)

"""
How far the gap after the first `n` characters of its text is from the left of
the text. When there are fewer than that, it's the gap after them all: an app
can give the field a shorter text while its caret is still where it was.
"""
width_to(input::TextInput, n::Int) = begin
  gaps = text_offsets(font(input), shown(input))
  px(gaps[min(n + 1, end)])
end

"""
The typed text, or the placeholder in grey when nothing has been typed. It's in
a box that cuts it off at the left and right, and it moves left by `scroll`.
"""
content(input::TextInput) = begin
  empty = isempty(input.text)
  # Text of many colours is laid out with none, and `draw` paints each piece in its own
  text = Text(empty ? input.placeholder : shown(input),
              size=text_size(input), family=family(input), wrap=WrapMode.none,
              color=empty ? something(input.placeholder_color, theme(input).dim) : coloured(input) ? RGBA(0, 0, 0, 0) : ink(input))
  Row(width(grow=GrowType.Grow), clip_x=true, Box(offset_x=-follow_caret!(input), text))
end

"Move the text sideways so that the caret is in view. It returns how far left the text has moved."
follow_caret!(input::TextInput) = begin
  isempty(input.text) && return input.scroll = 0px
  (focused(input) || input.scroll > 0px) || return input.scroll
  view = text_view(input)
  view === nothing && return input.scroll
  room = max(0px, view.width - 2px)   # the caret needs a little room at the right edge
  if focused(input)
    caret = width_to(input, input.cursor)
    input.scroll = clamp(input.scroll, max(0px, caret - room), caret)
  end
  input.scroll = clamp(input.scroll, 0px, max(0px, text_width(font(input), shown(input)) - room))
end

inputs(input::TextInput) = begin
  (input.colours === nothing && (input.look === nothing || input.pure_look)) || return nothing
  foc = focused(input)
  vw = isempty(input.text) ? 0px : ((v = text_view(input); v === nothing ? 0px : v.width))
  (input.text, input.placeholder, input.hidden, input.font_family, input.font_size,
   input.color, input.placeholder_color, input.cursor, input.scroll, foc, vw)
end

describe(input::TextInput) = begin
  input.look === nothing || return input.look(input, content(input))
  Row(width(grow=GrowType.Grow), height(36px * scale(theme(input))),
    padding(8px * scale(theme(input))),
    border(1px, :solid, theme(input).line),
    radius(4px),
    Box(width(grow=GrowType.Grow), height(grow=GrowType.Grow), content(input)))
end

"The text that's in the field"
integrate(input::TextInput) = input.text

# Tab goes from one field to the next. A field that Tab comes to has all its text selected, so that typing replaces it.
tabstop(::TextInput) = true
tabbed!(input::TextInput) = (input.anchor = 0; input.cursor = length(input.text); touch!(input))

has_selection(input::TextInput) = input.anchor != input.cursor
selection_range(input::TextInput) = (min(input.cursor, input.anchor), max(input.cursor, input.anchor))
touch!(input::TextInput) = (input.last_action = time(); nothing)

# Get the first n characters of a string (0 returns "")
head(s::String, n::Int) = String(first(s, n))
# Get everything after the first n characters
tail(s::String, n::Int) = String(last(s, max(0, length(s) - n)))

"The text that's selected"
selection(input::TextInput) = ((lo, hi) = selection_range(input); head(tail(input.text, lo), hi - lo))

delete_selection!(input::TextInput) = begin
  lo, hi = selection_range(input)
  change!(input) do
    input.text = head(input.text, lo) * tail(input.text, hi)
    input.cursor = lo
  end
  input.cursor = lo
  input.anchor = lo
  touch!(input)
end

"Put `s` where the caret is, in place of anything that's selected"
type!(input::TextInput, s::AbstractString) = begin
  lo, hi = selection_range(input)
  change!(input) do
    input.text = head(input.text, lo) * s * tail(input.text, hi)
    input.cursor = lo + length(s)
  end
  input.anchor = input.cursor
  touch!(input)
end

"Move the caret to `pos`. With `extend` the selection grows or shrinks to reach it."
move!(input::TextInput, pos::Int, extend::Bool=false) = begin
  input.cursor = clamp(pos, 0, length(input.text))
  extend || (input.anchor = input.cursor)
  touch!(input)
end

"Delete the characters from `lo` to `hi`, and leave the caret there"
cut!(input::TextInput, lo::Int, hi::Int) = begin
  input.cursor, input.anchor = lo, hi
  delete_selection!(input)
end

# --- letters ---

"Where the letter before the caret starts. An emoji, or a letter with its accent, can be many characters."
letter_start(input::TextInput, pos=input.cursor) = begin
  start = 0
  for letter in graphemes(input.text)
    start + length(letter) >= pos && break
    start += length(letter)
  end
  start
end

"Where the letter after the caret ends"
letter_end(input::TextInput, pos=input.cursor) = begin
  stop = 0
  for letter in graphemes(input.text)
    stop += length(letter)
    stop > pos && break
  end
  stop
end

# --- words ---

isword(c::Char) = isletter(c) || isnumeric(c) || c == '_'

"Where the word before the caret starts"
word_start(input::TextInput, pos=input.cursor) = begin
  chars = collect(input.text)
  while pos > 0 && !isword(chars[pos]); pos -= 1 end
  while pos > 0 && isword(chars[pos]); pos -= 1 end
  pos
end

"Where the word after the caret ends"
word_end(input::TextInput, pos=input.cursor) = begin
  chars = collect(input.text)
  n = length(chars)
  while pos < n && !isword(chars[pos + 1]); pos += 1 end
  while pos < n && isword(chars[pos + 1]); pos += 1 end
  pos
end

"Select the word that `pos` is in or beside"
select_word!(input::TextInput, pos::Int) = begin
  chars = collect(input.text)
  lo = hi = pos
  while lo > 0 && isword(chars[lo]); lo -= 1 end
  while hi < length(chars) && isword(chars[hi + 1]); hi += 1 end
  input.anchor, input.cursor = lo, hi
  touch!(input)
end

# --- keyboard handler ---

# The key that goes with A, C, D, X and V: Cmd on a Mac and Ctrl elsewhere
const command = Sys.isapple() ? Keys.cmd : Keys.ctrl
# The key that moves or deletes a word: Opt on a Mac and Ctrl elsewhere
const word_mod = Sys.isapple() ? Keys.opt : Keys.ctrl

"""
Do what `key` does in a text field. It returns `handled` when the key did
something here, so that the nodes above don't act on it too. Keys it has no use
for, like Enter, Escape and the up and down arrows, go on up to them.
"""
handle_key!(input::TextInput, key, window) = begin
  shift = Keys.shft in window.keys
  cmd = command in window.keys
  word = word_mod in window.keys
  edge = Sys.isapple() && cmd
  n = length(input.text)
  # With Shift these are another shortcut, which the nodes above may have
  if cmd && !shift && key == Keys.a
    input.anchor = 0
    move!(input, n, true)
  elseif cmd && !shift && key == Keys.d
    # An empty field has no word to select, so the nodes above can have the key
    n == 0 && return nothing
    select_word!(input, input.cursor)
  elseif cmd && !shift && key == Keys.c
    has_selection(input) && !input.hidden && clipboard!(window, selection(input))
  elseif cmd && !shift && key == Keys.x
    has_selection(input) && !input.hidden && (clipboard!(window, selection(input)); delete_selection!(input))
  elseif cmd && key == Keys.v
    # A field holds one line, so the lines of what's pasted are joined with spaces
    type!(input, replace(clipboard(window), r"\r?\n|\r" => " "))
  elseif cmd && key == Keys.z
    undo_typing!(input; again=shift) || return nothing
  elseif key == Keys.left
    if edge
      move!(input, 0, shift)
    elseif word
      move!(input, word_start(input), shift)
    elseif has_selection(input) && !shift
      move!(input, selection_range(input)[1])
    else
      move!(input, letter_start(input), shift)
    end
  elseif key == Keys.right
    if edge
      move!(input, n, shift)
    elseif word
      move!(input, word_end(input), shift)
    elseif has_selection(input) && !shift
      move!(input, selection_range(input)[2])
    else
      move!(input, letter_end(input), shift)
    end
  elseif key == Keys.home
    move!(input, 0, shift)
  elseif key == Keys._end
    move!(input, n, shift)
  elseif key == Keys.backspace
    if has_selection(input)
      delete_selection!(input)
    elseif input.cursor > 0
      cut!(input, edge ? 0 : word ? word_start(input) : letter_start(input), input.cursor)
    else
      # At the start of the field it has nothing to take away, so the node above the field can use it,
      # like a field of addresses that takes away the last address
      return nothing
    end
  elseif key == Keys.delete
    if has_selection(input)
      delete_selection!(input)
    elseif input.cursor < n
      cut!(input, input.cursor, word ? word_end(input) : letter_end(input))
    end
  else
    return nothing
  end
  handled
end

# --- finding a character from a place on screen ---

"The text of the field in the last layout, or `nothing` if it hasn't been laid out"
find_concrete_text(::Nothing) = nothing
find_concrete_text(tree::ConcreteText) = tree
find_concrete_text(tree::ConcreteRect) = begin
  for child in tree.children
    result = find_concrete_text(child)
    result !== nothing && return result
  end
  nothing
end

"The box that the text shows through in the last layout: the one that cuts it off at the left and right"
text_view(input::TextInput) = begin
  ct = find_concrete_text(rect(input))
  ct === nothing ? nothing : ct.parent.parent
end

"Which gap between characters is nearest to `x`, a place across the window. 0 is before the first character."
index_at(input::TextInput, x::px) = begin
  ct = find_concrete_text(rect(input))
  (ct === nothing || isempty(input.text)) && return 0
  gaps = text_offsets(font(input), shown(input))
  away = abs.(gaps .- (x - ct.left).value)
  # The characters of one emoji have their gaps in one place, and the last of them is after it
  findlast(==(minimum(away)), away) - 1
end

# --- event handlers ---

cursor(::TextInput) = :ibeam

# A click gives the field the keyboard and puts the caret where it lands. A second click in the
# same place, soon after, selects the word there. With Shift it selects from where the caret was.
onkey(input::TextInput, e::KeyPress{Keys.mouse_left}) = begin
  focus(input)
  pos = index_at(input, e.window.mouse[1])
  input.picked_word = time() - input.last_click < 0.4 && pos == input.cursor && !has_selection(input)
  input.picked_word ? select_word!(input, pos) : move!(input, pos, Keys.shft in e.window.keys)
  input.last_click = time()
  handled
end
onkey(input::TextInput, e::KeyPress{K}) where K = begin
  input.pressed !== nothing && input.pressed(input, K, e.window) === handled && return handled
  handle_key!(input, K, e.window)
end
# Dragging selects from where the button went down. After a double click the word stays selected.
onmouse(input::TextInput, e::MouseMove) = begin
  Keys.mouse_left in e.window.keys || return
  input.picked_word || move!(input, index_at(input, e.position[1]), true)
  handled   # the drag is the field's, so the nodes above don't act on it too
end

# What the keyboard types goes in at the caret
ontype(input::TextInput, e::Typed) = begin
  iscntrl(e.char) && return nothing
  type!(input, string(e.char))
  handled
end

# --- the caret and the selection ---

"True when key presses go to `input`. Only then does it show a caret."
focused(input::TextInput) = (w = window_of(input); w !== nothing && w.focus === input)

"True for the half of each second that the caret shows. It always shows just after a key press."
caret_shows(input::TextInput) = (elapsed = time() - input.last_action; elapsed < 0.5 || mod(elapsed - 0.5, 1.0) < 0.5)

paint_key(input::TextInput, ui) = begin
  foc = focused(input)
  # The caret blinks, so the window has to draw again while the field has the keyboard
  foc && redraw_in!(input, 0.5)
  input.colours !== nothing && return :always
  (input.text, input.cursor, input.anchor, input.scroll, foc, foc && caret_shows(input), ink(input))
end

draw(ctx, size, ui::ConcreteRect, input::TextInput) = begin
  ct = find_concrete_text(ui)
  ct === nothing && return
  m = font_metrics(font(input))
  baseline = ct.top + px(m.capHeight)   # where the renderer puts it
  top, bottom = baseline + px(m.ascent), baseline + px(m.descent)
  view = ct.parent.parent
  # The selection and the caret are cut off where the text is
  with_clip(ctx, view.left - 1px, top, view.width + 2px, bottom - top) do
    coloured(input) && paint_pieces(ctx, input, ct.left, baseline)
    # Only the field with the keyboard shows its selection, so that Tab doesn't leave a trail of them
    if focused(input) && has_selection(input)
      lo, hi = selection_range(input)
      left, right = minmax(width_to(input, lo), width_to(input, hi))   # Arabic goes from right to left
      rectangle(ctx, ct.left + left, top, right - left, bottom - top, background=RGBA(0.26, 0.52, 0.96, 0.3), border=0px)
    end
    if focused(input)
      x = ct.left + (isempty(input.text) ? 0px : width_to(input, input.cursor))
      w = window_of(input)
      w !== nothing && isopen(w) && set_ime_rect!(w, clamp(x, view.left, view.left + view.width), top, 1px, bottom - top)
      caret_shows(input) && line(ctx, Vec2{px}(x, top), Vec2{px}(x, bottom), 1.5px, ink(input))
    end
  end
end

"Paint each piece of the text in the colour that `colours` gives it, from `left` along the line `baseline`"
paint_pieces(ctx, input::TextInput, left, baseline) = begin
  chars = collect(input.text)
  f = font(input)
  at = 0
  for (n, colour) in input.colours(input.text)
    n = min(n, length(chars) - at)
    n > 0 || continue
    text(ctx, (left + width_to(input, at), baseline), f, something(colour, ink(input)), String(chars[at+1:at+n]))
    at += n
  end
  # What `colours` leaves out has the field's own colour
  at < length(chars) && text(ctx, (left + width_to(input, at), baseline), f, ink(input), String(chars[at+1:end]))
  nothing
end

export TextInput, describe, Typing, change!, forget_typing!, undo_typing!
