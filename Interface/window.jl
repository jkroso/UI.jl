# Window chrome on macOS: hiding the title bar, moving the window by dragging
# the app's own top bar instead, dark mode and the system's own menus. None of
# it does anything on other systems.

@use "github.com/jkroso/MiniFB.jl" AbstractWindow Keys KeyPress KeyRelease onkey redraw onfiledrop stale! cursor_pos wake! native_handle onpinch scrolled_by_wheel register_drag_types! set_drag_handler! backend_name drag_by_mouse! dark_title_bar! colour_title_bar! full_screen! is_full_screen
@use "./objc" libobjc cls sel msg send get_value nsstring jstring with_pool
@use "github.com/jkroso/Font.jl/units" px

nswindow(w::AbstractWindow) = native_handle(w)
hwnd(w::AbstractWindow) = native_handle(w)

const full_size_content = UInt(1) << 15 # NSWindowStyleMaskFullSizeContentView
const title_hidden = 1                   # NSWindowTitleHidden

"""
Hide the window's title bar, the way Finder does. The app's content then runs
up to the top edge of the window, and the close, minimise and zoom buttons
float over its top left corner, so leave about 70px × 40px clear there.
`place_window_buttons!` moves them. Without a title bar the window can only be
moved by dragging somewhere that calls `drag_window!`. Call it once the window
is open, e.g. from `onopen`.
"""
hide_titlebar!(w::AbstractWindow) = begin
  (Sys.isapple() && isopen(w)) || return w
  win = nswindow(w)
  with_pool() do
    send(win, "setStyleMask:", get_value(UInt, win, "styleMask") | full_size_content)
    send(win, "setTitlebarAppearsTransparent:", true)
    send(win, "setTitleVisibility:", title_hidden)
  end
  w
end

# --- where the close, minimise and zoom buttons go ---------------------------------
#
# macOS puts the middle of the close button about 16px from the window's top and
# left edges. An app whose top bar is taller than that can move the buttons down,
# so they line up with what's in its bar. macOS puts them back each time it lays
# out the title bar: when the window changes size, gains or loses focus, turns
# dark or light, or leaves full screen. The window tells a small class after
# each of those, and the buttons move again before anything is drawn. Electron
# moves the buttons in the same way for its `trafficLightPosition`.

const full_screen = UInt(1) << 14        # NSWindowStyleMaskFullScreen
const close_button, minimise_button, zoom_button = 0, 1, 2   # NSWindowButton

struct NSRect
  x::Float64
  y::Float64
  width::Float64
  height::Float64
end

# On an Intel Mac, a method that gives back a struct this big has its own objc_msgSend
@eval frame_of(view) = ccall(($(QuoteNode(Sys.ARCH == :x86_64 ? :objc_msgSend_stret : :objc_msgSend)), libobjc),
                             NSRect, (Ptr{Cvoid}, Ptr{Cvoid}), view, sel("frame"))
set_frame!(view, r::NSRect) = ccall((:objc_msgSend, libobjc), Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, NSRect), view, sel("setFrame:"), r)
window_button(win, kind) = ccall((:objc_msgSend, libobjc), Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Int), win, sel("standardWindowButton:"), kind)
"The strip along the top of the window that holds the buttons"
title_bar(close) = msg(msg(close, "superview"), "superview")

const button_places = Dict{Ptr{Cvoid},NTuple{2,Float64}}()   # each NSWindow whose buttons moved, and where its close button's middle goes
const button_fades = Dict{Ptr{Cvoid},Float64}()              # each NSWindow whose buttons faded, and how much they show, from 0 to 1
const button_watcher = Ref{Ptr{Cvoid}}(C_NULL)
const placing = Ref(false)   # true while the buttons move, so that their own moves don't move them again
# What the window tells the watcher after macOS lays out its title bar
const window_changes = ("NSWindowDidResizeNotification", "NSWindowDidBecomeKeyNotification", "NSWindowDidResignKeyNotification",
                        "NSWindowDidBecomeMainNotification", "NSWindowDidResignMainNotification",
                        "NSWindowDidEnterFullScreenNotification", "NSWindowDidExitFullScreenNotification", "NSWindowWillCloseNotification")

"True when the watcher already hears about the NSWindow `win`"
watched(win) = haskey(button_places, win) || haskey(button_fades, win)

points(x::Real) = Float64(x)
points(x) = Float64(convert(px, x).value)

"""
Move the close, minimise and zoom buttons of a window without a title bar (see
`hide_titlebar!`) so the middle of the close button is `x` from the window's
left edge and `y` from its top. The other two keep their gaps to it. To line
the buttons up with a top bar that's 44px tall, `y` is 22px. They stay there
when macOS lays out the title bar again. In full screen they go back to where
macOS puts them.

    onopen(::App, w::Window) = place_window_buttons!(hide_titlebar!(w), 22px, 22px)
"""
place_window_buttons!(w::AbstractWindow, x, y) = begin
  (Sys.isapple() && isopen(w)) || return w
  win = nswindow(w)
  with_pool() do
    watched(win) || watch_window(win)
    button_places[win] = (points(x), points(y))
    # A title bar that macOS still has to lay out would put the buttons back later
    msg(msg(msg(win, "contentView"), "superview"), "layoutSubtreeIfNeeded")
    place_buttons(win)
  end
  w
end

"True when the window fills a screen of its own, as the green button of its title bar makes it on a Mac. A window that isn't on the screen never does."
fills_screen(w::AbstractWindow) = isopen(w) && (Sys.isapple() ? get_value(UInt, nswindow(w), "styleMask") & full_screen != 0 : is_full_screen(w))

"""
Make the window fill a screen of its own, as the green button of its title bar
does, or with `on` false put it back. macOS and a Linux desktop take a moment
to do it, and `fills_screen` is true only once it's done. On Windows and Linux
the window has no title bar meanwhile, so the app needs a way back, like F11.
A window that isn't on the screen stays as it is.
"""
fill_screen!(w::AbstractWindow, on::Bool=true) = begin
  isopen(w) || return w
  Sys.isapple() || return (full_screen!(w, on); w)
  fills_screen(w) == on || with_pool(() -> msg(nswindow(w), "toggleFullScreen:", C_NULL))
  w
end

"""
Fade the close, minimise and zoom buttons of a window without a title bar (see
`hide_titlebar!`) so they show by `alpha`: 0 hides them, and 1 shows them as
macOS draws them. An app whose top bar slides out of sight can fade them with
it. Hidden buttons take no clicks, so a click there goes to the app. They stay
as they are when macOS lays out the title bar again. In full screen macOS
shows them with its menu bar, so there they always show.

    fade_window_buttons!(w, 0)   # the bar has gone
"""
fade_window_buttons!(w::AbstractWindow, alpha) = begin
  (Sys.isapple() && isopen(w)) || return w
  win = nswindow(w)
  a = clamp(Float64(alpha), 0.0, 1.0)
  get(button_fades, win, 1.0) == a && return w
  with_pool() do
    watched(win) || watch_window(win)
    button_fades[win] = a
    fade_buttons(win)
  end
  w
end

"Show the buttons of the NSWindow `win` as much as `button_fades` says"
fade_buttons(win) = begin
  a = get_value(UInt, win, "styleMask") & full_screen == 0 ? get(button_fades, win, 1.0) : 1.0
  for kind in (close_button, minimise_button, zoom_button)
    button = window_button(win, kind)
    button == C_NULL && continue
    send(button, "setAlphaValue:", a)
    send(button, "setHidden:", a == 0)
  end
end

"Put the buttons of the NSWindow `win` where `button_places` says"
place_buttons(win) = begin
  placing[] && return
  get_value(UInt, win, "styleMask") & full_screen == 0 || return
  buttons = map(kind -> window_button(win, kind), (close_button, minimise_button, zoom_button))
  any(==(C_NULL), buttons) && return
  placing[] = true
  try
    x, y = button_places[win]
    # The strip is made 2y tall, so the buttons' middles are y from its top and
    # from its bottom alike. Then it doesn't matter which edge it measures from.
    strip = title_bar(buttons[1])
    now = frame_of(strip)
    wanted = NSRect(now.x, frame_of(win).height - 2y, now.width, 2y)
    now == wanted || set_frame!(strip, wanted)
    close = frame_of(buttons[1])
    gap = frame_of(buttons[2]).x - close.x
    for (i, button) in enumerate(buttons)
      now = frame_of(button)
      wanted = NSRect(x - close.width / 2 + (i - 1) * gap, y - now.height / 2, now.width, now.height)
      now == wanted || set_frame!(button, wanted)
    end
  finally
    placing[] = false
  end
end

"""
macOS calls this after it lays out the title bar of a window whose buttons
moved, and when the window closes. It also calls it when the strip that holds
the buttons changes size, which it does when the window turns dark or light.
"""
window_changed(self::Ptr{Cvoid}, cmd::Ptr{Cvoid}, note::Ptr{Cvoid})::Cvoid = begin
  try
    name = jstring(msg(note, "name"))
    thing = msg(note, "object")
    win = startswith(name, "NSView") ? msg(thing, "window") : thing
    if name == "NSWindowWillCloseNotification"
      if watched(win)
        delete!(button_places, win)
        delete!(button_fades, win)
        for thing in (win, title_bar(window_button(win, close_button)))
          ccall((:objc_msgSend, libobjc), Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
                notifications(), sel("removeObserver:name:object:"), self, C_NULL, thing)
        end
      end
    # In full screen the strip sits in a window of its own, which isn't in `button_places`
    elseif watched(win)
      haskey(button_places, win) && place_buttons(win)
      haskey(button_fades, win) && fade_buttons(win)
    end
  catch err
    # An error mustn't go back into macOS's own code
    @error "Couldn't move the window's buttons" exception=(err, catch_backtrace())
  end
  nothing
end

notifications() = msg(cls("NSNotificationCenter"), "defaultCenter")

"Have the NSWindow `win` tell the watcher each time macOS lays out its title bar again"
watch_window(win) = begin
  if button_watcher[] == C_NULL
    class = cls("UIWindowWatcher")
    if class == C_NULL
      class = ccall((:objc_allocateClassPair, libobjc), Ptr{Cvoid}, (Ptr{Cvoid}, Cstring, Csize_t), cls("NSObject"), "UIWindowWatcher", 0)
      ccall((:objc_registerClassPair, libobjc), Cvoid, (Ptr{Cvoid},), class)
    end
    # The class outlives this file when the file is loaded again, so give it the function as it is now
    ccall((:class_replaceMethod, libobjc), Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Cstring), class, sel("windowChanged:"),
          @cfunction(window_changed, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid})), "v@:@")
    button_watcher[] = msg(msg(class, "alloc"), "init")
  end
  watched = [(name, win) for name in window_changes]
  close = window_button(win, close_button)
  close == C_NULL || push!(watched, ("NSViewFrameDidChangeNotification", title_bar(close)))
  for (name, thing) in watched
    ccall((:objc_msgSend, libobjc), Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
          notifications(), sel("addObserver:selector:name:object:"), button_watcher[], sel("windowChanged:"), nsstring(name), thing)
  end
end

"""
Move the window with the mouse, starting from the press that's happening now.
Call it from a `KeyPress{Keys.mouse_left}` handler on an empty part of your top
bar. It returns when the mouse button is released.
"""
drag_window!(w::AbstractWindow) = begin
  !isopen(w) && return w
  if Sys.isapple()
    win = nswindow(w)
    with_pool() do
      event = msg(msg(cls("NSApplication"), "sharedApplication"), "currentEvent")
      event == C_NULL || msg(win, "performWindowDragWithEvent:", event)
    end
  elseif drag_by_mouse!(w)
    # MiniFB's own window on Windows or Linux asked the system to do it
  elseif Sys.iswindows()
    win = hwnd(w)
    if win != C_NULL
      ccall((:ReleaseCapture, "user32"), Cint, ())
      ccall((:SendMessageW, "user32"), Cssize_t, (Ptr{Cvoid}, Cuint, Csize_t, Cssize_t),
            win, Cuint(0x00A1), Csize_t(2), Cssize_t(0))   # WM_NCLBUTTONDOWN, HTCAPTION
    end
  else
    return w
  end
  # The drag uses up the release, so the window never hears the button go up
  Keys.mouse_left in w.keys && (w.keys ⊻= Keys.mouse_left)
  w
end

"True when the system is in dark mode. It follows the setting as it changes."
dark_mode() = Sys.iswindows() ? windows_dark() : !Sys.isapple() ? desktop_dark() : with_pool() do
  app = msg(cls("NSApplication"), "sharedApplication")
  occursin("Dark", jstring(msg(msg(app, "effectiveAppearance"), "name")))
end

"Windows keeps a 0 for its apps to be dark, and no number at all until the person has chosen"
windows_dark() = begin
  light, size = Ref{UInt32}(1), Ref{UInt32}(4)
  key, name = "Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize", "AppsUseLightTheme"
  failed = ccall((:RegGetValueW, "advapi32"), Int32, (UInt, Cwstring, Cwstring, UInt32, Ptr{Cvoid}, Ref{UInt32}, Ref{UInt32}),
                 0xffffffff80000001, key, name, 0x10, C_NULL, light, size)
  failed == 0 && light[] == 0
end

const desktop_is_dark = Ref(false)
const desktop_asked = Ref(0.0)
const desktop_asking = Threads.Atomic{Bool}(false)
"""
A Linux desktop says if it's dark when it's asked, by a program that takes a few
milliseconds. So it's asked at most every five seconds, on another thread, and
the windows are drawn again when the answer changes.
"""
desktop_dark() = begin
  now, first = time(), desktop_asked[] == 0
  if now - desktop_asked[] > 5 && !Threads.atomic_xchg!(desktop_asking, true)
    desktop_asked[] = now
    ask() = try
      dark = asked_dark()
      dark == desktop_is_dark[] || (desktop_is_dark[] = dark; first || wake!())
    finally
      desktop_asking[] = false
    end
    first ? ask() : Threads.@spawn ask()
  end
  desktop_is_dark[]
end

"Ask the desktop's portal, which GNOME, KDE and others answer, and then GNOME's own settings"
asked_dark() = begin
  answer(cmd) = try readchomp(pipeline(cmd, stderr=devnull)) catch; "" end
  said = answer(`gdbus call --session --timeout 1 --dest org.freedesktop.portal.Desktop --object-path /org/freedesktop/portal/desktop --method org.freedesktop.portal.Settings.Read org.freedesktop.appearance color-scheme`)
  m = match(r"uint32 (\d)", said)
  m === nothing || return m[1] == "1"
  occursin("dark", answer(`gsettings get org.gnome.desktop.interface color-scheme`))
end

"""
Draw the parts of the window that the OS draws, like the title bar and the
window's edge, in dark or light mode. Your app draws everything else, so it
picks its own colours to match.
"""
set_dark!(w::AbstractWindow, dark::Bool) = begin
  !isopen(w) && return w
  if Sys.isapple()
    with_pool() do
      name = nsstring(dark ? "NSAppearanceNameDarkAqua" : "NSAppearanceNameAqua")
      msg(nswindow(w), "setAppearance:", msg(cls("NSAppearance"), "appearanceNamed:", name))
    end
  elseif dark_title_bar!(w, dark)
    # MiniFB's own window on Windows or Linux asked the system to do it
  elseif Sys.iswindows()
    win = hwnd(w)
    if win != C_NULL
      val = Ref{Cint}(dark ? 1 : 0)
      # DWMWA_USE_IMMERSIVE_DARK_MODE: 20 on Windows 10 20H1+/11, 19 on earlier Windows 10
      for attr in (UInt32(20), UInt32(19))
        try
          ccall((:DwmSetWindowAttribute, "dwmapi"), Int32, (Ptr{Cvoid}, UInt32, Ptr{Cvoid}, UInt32),
                win, attr, val, UInt32(sizeof(Cint))) == 0 && break
        catch
          break
        end
      end
    end
  end
  w
end

"""
Draw the title bar in the colour `bar` and its words in `words`, so that it goes
with what the window shows under it. Only Windows 11 can. It's for a window that
has a title bar: see `hide_titlebar!` for a Mac. Call it in each frame if you like.
"""
colour_titlebar!(w::AbstractWindow, bar, words) = (Sys.isapple() || !isopen(w) || colour_title_bar!(w, bar, words); w)

# --- the system's menu ---------------------------------------------------------
#
# macOS draws this menu and runs it, so it looks and works like every other
# menu on the Mac: its shape, its highlight, the arrow keys and Return. macOS
# tells an object which item was chosen, so there's a small class for that.

struct NSPoint
  x::Float64
  y::Float64
end

const on_choice = Ref{Any}(nothing)           # what to call with the item that's chosen from the menu that's showing
const choices = Tuple[]                       # the place of each item of that menu. An item's tag is its place in this list.
const menu_target = Ref{Ptr{Cvoid}}(C_NULL)

"macOS calls this with the item that was chosen"
note_choice(self::Ptr{Cvoid}, cmd::Ptr{Cvoid}, item::Ptr{Cvoid})::Cvoid = begin
  try
    tag = get_value(Int, item, "tag")
    (on_choice[] === nothing || !(1 <= tag <= length(choices))) || Base.invokelatest(on_choice[], choices[tag]...)
  catch err
    # An error mustn't go back into macOS's own code
    @error "A menu's `onselect` failed" exception=(err, catch_backtrace())
  end
  nothing
end

"The object that each item of a menu tells when it's chosen"
target() = begin
  menu_target[] == C_NULL || return menu_target[]
  class = cls("UIMenuTarget")
  if class == C_NULL
    class = ccall((:objc_allocateClassPair, libobjc), Ptr{Cvoid}, (Ptr{Cvoid}, Cstring, Csize_t), cls("NSObject"), "UIMenuTarget", 0)
    ccall((:objc_registerClassPair, libobjc), Cvoid, (Ptr{Cvoid},), class)
  end
  # The class outlives this file when the file is loaded again, so give it the function as it is now
  ccall((:class_replaceMethod, libobjc), Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Cstring), class, sel("choose:"),
        @cfunction(note_choice, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid})), "v@:@")
  menu_target[] = msg(msg(class, "alloc"), "init")
end

"""
Show a macOS menu of `items` in the window and wait until it closes. Each of
`items` is one of these:

- a title, like `"Copy"`
- `"-"`, which is a line between two groups of items
- `title => items`, which is an item that opens a menu of its own

When an item is chosen, `onselect` is called with its place in `items`. For an
item of a menu inside the menu, it's called with the place of the item that
opens that menu, then the item's place in that menu: `onselect(4, 2)` for
"Table" below. `off` holds the places of the items that are grey and can't be
chosen: `off=[1, (4, 2)]`. `ticked` holds the places of the items that have a
tick, like the one way of several that a list is sorted now.

The menu's top left corner is at `at`, which is where the mouse is unless you
give another place.

It's true when the menu was shown. It's false when there's no macOS window to
show it in, so that you can show a menu of your own with `show_menu!`.

    system_menu(window, ["Copy", "Paste", "-", "Insert" => ["Heading", "Table"]], (place...) -> println("chose ", place))
"""
system_menu(w::AbstractWindow, @nospecialize(items::Vector), @nospecialize(onselect); at=w.mouse, @nospecialize(off=()), @nospecialize(ticked=())) = begin
  (Sys.isapple() && isopen(w)) || return false
  items_v = items isa Vector{Any} ? items : Any[x for x in items]
  off_v = Any[x for x in off]
  ticked_v = Any[x for x in ticked]
  system_menu_impl!(w, items_v, onselect, (Float64(at[1].value), Float64(at[2].value)), off_v, ticked_v)
end

system_menu_impl!(w::AbstractWindow, items::Vector{Any}, @nospecialize(onselect), at::Tuple{Float64,Float64}, off::Vector{Any}, ticked::Vector{Any}) = begin
  on_choice[] = onselect
  empty!(choices)
  # Nothing draws while the menu is open. So draw now what changed just before it, like a mark on the thing the menu is for.
  Base.invokelatest(redraw, w)
  with_pool() do
    menu = native_menu(items, off, Int[]; ticked=ticked)
    # The menu goes in the window's own view, so it's dark when the window is.
    # The view measures up from its bottom edge, and the window measures down from its top.
    view = msg(nswindow(w), "contentView")
    place = NSPoint(at[1], Float64(w.size[2].value) - at[2])
    ccall((:objc_msgSend, libobjc), Bool, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, NSPoint, Ptr{Cvoid}),
          menu, sel("popUpMenuPositioningItem:atLocation:inView:"), C_NULL, place, view)
  end
  # The menu uses up the release of the button that opened it, so the window never hears it go up
  for key in (Keys.mouse_right, Keys.mouse_left)
    key in w.keys && (w.keys ⊻= key)
  end
  true
end

"An NSMenu of `items`. `path` is the place of the item that opens it, or `Int[]` for the menu itself."
native_menu(items::Vector{Any}, off::Vector{Any}, path::Vector{Int}; ticked::Vector{Any}=Any[]) = begin
  menu = msg(msg(msg(cls("NSMenu"), "alloc"), "init"), "autorelease")
  send(menu, "setAutoenablesItems:", false)
  for (i, entry) in enumerate(items)
    place = isempty(path) ? (i,) : Tuple(vcat(path, i))
    title = entry isa Pair ? first(entry) : entry
    item = if title == "-"
      msg(cls("NSMenuItem"), "separatorItem")
    else
      # An item that opens a menu has nothing to tell when it's clicked
      action = entry isa Pair ? C_NULL : sel("choose:")
      made = ccall((:objc_msgSend, libobjc), Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
                   msg(cls("NSMenuItem"), "alloc"), sel("initWithTitle:action:keyEquivalent:"), nsstring(string(title)), action, nsstring(""))
      if entry isa Pair
        sub = last(entry)
        sub_v = sub isa Vector{Any} ? sub : Any[x for x in sub]
        msg(made, "setSubmenu:", native_menu(sub_v, off, [path; i]; ticked=ticked))
      else
        msg(made, "setTarget:", target())
        push!(choices, place)
        send(made, "setTag:", length(choices))
      end
      (place in off || (length(place) == 1 && i in off)) && send(made, "setEnabled:", false)
      (place in ticked || (length(place) == 1 && i in ticked)) && send(made, "setState:", 1)
      msg(made, "autorelease")
    end
    msg(menu, "addItem:", item)
  end
  menu
end

# --- a pinch on the trackpad -------------------------------------------------------
#
# On the native macOS backend, MiniFBView delivers `magnifyWithEvent:` directly
# to `MiniFB.onpinch`. Under GLFW, GLFW's view doesn't implement it, so the
# view's class gets that method here and passes each pinch on to `onpinch`.

const pinched = Dict{Ptr{Cvoid},WeakRef}()   # each NSWindow that passes its pinches on, and the window it's for

"macOS calls this on the window's view for each step of a pinch"
magnified(self::Ptr{Cvoid}, cmd::Ptr{Cvoid}, event::Ptr{Cvoid})::Cvoid = begin
  try
    ref = get(pinched, msg(event, "window"), nothing)
    w = ref === nothing ? nothing : ref.value
    w === nothing || invokelatest(onpinch, w, 1 + get_value(Float64, event, "magnification"))
  catch err
    # An error mustn't go back into macOS's own code
    @error "Couldn't pass on a pinch" exception=(err, catch_backtrace())
  end
  nothing
end

"Have macOS tell `onpinch` about each pinch in the window. Call it once the window is open."
watch_pinch!(w::AbstractWindow) = begin
  (Sys.isapple() && isopen(w)) || return w
  backend_name() === :macos && return w
  win = nswindow(w)
  with_pool() do
    class = ccall((:object_getClass, libobjc), Ptr{Cvoid}, (Ptr{Cvoid},), msg(win, "contentView"))
    # The class outlives this file when the file is loaded again, so give it the function as it is now
    ccall((:class_replaceMethod, libobjc), Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Cstring), class, sel("magnifyWithEvent:"),
          @cfunction(magnified, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid})), "v@:@")
  end
  filter!(p -> p.second.value !== nothing, pinched)   # windows that have gone
  pinched[win] = WeakRef(w)
  w
end

# --- a swipe that goes back or forward ---------------------------------------------
#
# macOS sends a swipe of three fingers across the trackpad to the window's view
# as `swipeWithEvent:`. So does a mouse whose own app makes its side buttons go
# back and forward, like Logi Options+ with an MX Master. GLFW's view doesn't
# have that method, so the view's class gets it here. A swipe to the left comes
# to the app as a click of the mouse's back button, `Keys.mouse_back`, and a
# swipe to the right as a click of its forward button, as from a mouse that
# sends those buttons as buttons.

const swiped = Dict{Ptr{Cvoid},WeakRef}()   # each NSWindow that passes its swipes on, and the window it's for

"""
The side button of a mouse that a swipe stands for, or nothing for a swipe up
or down. macOS gives a swipe to the left a `deltaX` over 0, and a browser goes
back for it.
"""
swipe_button(dx::Real) = dx > 0 ? Keys.mouse_back : dx < 0 ? Keys.mouse_forward : nothing

"Press and let go of the mouse button `key` in the window `w`, as a mouse that has that button does"
click_button!(w::AbstractWindow, key::Keys) = begin
  stale!(w)
  w.keys |= key
  invokelatest(onkey, w, KeyPress{key}(0, w))
  key in w.keys && (w.keys ⊻= key)
  invokelatest(onkey, w, KeyRelease{key}(0, w))
  nothing
end

"macOS calls this on the window's view for each swipe"
swiped_on(self::Ptr{Cvoid}, cmd::Ptr{Cvoid}, event::Ptr{Cvoid})::Cvoid = begin
  try
    ref = get(swiped, msg(event, "window"), nothing)
    w = ref === nothing ? nothing : ref.value
    key = swipe_button(get_value(Float64, event, "deltaX"))
    (w === nothing || key === nothing) || click_button!(w, key)
  catch err
    # An error mustn't go back into macOS's own code
    @error "Couldn't pass on a swipe" exception=(err, catch_backtrace())
  end
  nothing
end

"Have each swipe to the left or the right in the window click the mouse's back or forward button. Call it once the window is open."
watch_swipes!(w::AbstractWindow) = begin
  (Sys.isapple() && isopen(w)) || return w
  backend_name() === :macos && return w
  win = nswindow(w)
  with_pool() do
    class = ccall((:object_getClass, libobjc), Ptr{Cvoid}, (Ptr{Cvoid},), msg(win, "contentView"))
    # The class outlives this file when the file is loaded again, so give it the function as it is now
    ccall((:class_replaceMethod, libobjc), Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Cstring), class, sel("swipeWithEvent:"),
          @cfunction(swiped_on, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid})), "v@:@")
  end
  filter!(p -> p.second.value !== nothing, swiped)   # windows that have gone
  swiped[win] = WeakRef(w)
  w
end

# --- a drop that holds no file -----------------------------------------------------
#
# GLFW tells an app about the files that are dropped on its window, and about
# nothing else that's dropped. Some apps hand over data and no file: the
# Contacts app gives a contact as the text of a vCard. So the window's view
# takes that data too. It keeps the data in a file of its own, and the app
# hears about that file through `onfiledrop`, as it hears about a file from
# the Finder.
#
# Other apps promise a file, and write it only once they know where it goes.
# Photos makes a JPEG of a photo, with its edits, as it does for a drop on the
# Finder. Mail saves an attachment, and Safari a picture. The window takes the
# promise, and the app that made it writes each file into a new temporary
# folder. Then the app of the window hears about the file through
# `onfiledrop`, with `window.mouse` where the promise was dropped. Photos puts
# the path of its own copy of the photo beside the promise too, so a promise
# comes first.

"Each kind of data that a drop can hold, and the ending of the file that keeps it"
const DROPPED_DATA = ["public.vcard" => ".vcf"]
const dropped = Dict{Ptr{Cvoid},WeakRef}()   # each NSWindow that takes these drops, and the window it's for
# GLFW's own methods for a drop keep these names once `watch_drops!` has put `dropped_on` and `drag_entered` in their place
const GLFW_DROP = "glfwPerformDragOperation:"
const GLFW_ENTER = "glfwDraggingEntered:"
const copy_operation, generic_operation = UInt(1), UInt(4)   # NSDragOperationCopy, NSDragOperationGeneric

"True when the pasteboard `board` holds data of the kind `kind`"
holds(board, kind) = msg(board, "availableTypeFromArray:", msg(cls("NSArray"), "arrayWithObject:", nsstring(kind))) != C_NULL

"""
The file that keeps what the pasteboard `board` of a drop holds, or nothing
when it holds a file, or none of the kinds in `DROPPED_DATA`. The file is in
a new temporary folder.
"""
dropped_file(board) = begin
  holds(board, "public.file-url") && return nothing   # a file is GLFW's to pass on
  for (kind, ending) in DROPPED_DATA
    data = msg(board, "dataForType:", nsstring(kind))
    data == C_NULL && continue
    n = get_value(UInt, data, "length")
    n == 0 && continue
    path = joinpath(mktempdir(), "dropped" * ending)
    write(path, unsafe_wrap(Array, Ptr{UInt8}(msg(data, "bytes")), n))
    return path
  end
  nothing
end

"Where each drop of promised files was dropped, by the temporary folder that its files go into: the window, and the place in it"
const promised = Dict{String,Tuple{WeakRef,Any}}()

"The promises of files that the pasteboard `board` of a drop holds, as an NSArray, or C_NULL when it holds none"
promises(board) = begin
  kinds = msg(cls("NSArray"), "arrayWithObject:", cls("NSFilePromiseReceiver"))
  found = ccall((:objc_msgSend, libobjc), Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
                board, sel("readObjectsForClasses:options:"), kinds, C_NULL)
  found == C_NULL || get_value(UInt, found, "count") == 0 ? C_NULL : found
end

"""
Take the promises of files that the pasteboard `board` of a drop on the window
`w` holds, if it holds any. The app that made them writes the files into a new
temporary folder, and `promise_kept` passes each one on. It's false when the
pasteboard holds no promise.
"""
take_promises!(w, board, at) = begin
  found = promises(board)
  found == C_NULL && return false
  dir = mktempdir()
  filter!(p -> p.second[1].value !== nothing, promised)   # windows that have gone
  promised[dir] = (WeakRef(w), at)
  into = msg(cls("NSURL"), "fileURLWithPath:", nsstring(dir))
  # On the main queue, so that `promise_kept` runs on the thread that draws the window
  queue, options, reader = msg(cls("NSOperationQueue"), "mainQueue"), msg(cls("NSDictionary"), "dictionary"), reader_block()
  for i in 0:get_value(UInt, found, "count")-1
    receiver = ccall((:objc_msgSend, libobjc), Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, UInt), found, sel("objectAtIndex:"), i)
    ccall((:objc_msgSend, libobjc), Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
          receiver, sel("receivePromisedFilesAtDestination:options:operationQueue:reader:"), into, options, queue, reader)
  end
  true
end

"""
macOS calls this on the main thread when an app has written a file that it
promised, at `url`, or couldn't write it. The window that the promise was
dropped on hears about the file through `onfiledrop`, with its mouse where the
promise was dropped.
"""
promise_kept(block::Ptr{Cvoid}, url::Ptr{Cvoid}, error::Ptr{Cvoid})::Cvoid = begin
  try
    if error != C_NULL
      @warn "An app couldn't write the file that it promised" reason=with_pool(() -> jstring(msg(error, "localizedDescription")))
      return
    end
    path = with_pool(() -> jstring(msg(url, "path")))
    got = get(promised, dirname(path), nothing)
    w = got === nothing ? nothing : got[1].value
    (w === nothing || !ispath(path)) && return
    was = w.mouse
    w.mouse = got[2]
    stale!(w)   # the window draws again, as it does after a file is dropped
    try
      invokelatest(onfiledrop, w.ui, w, [path])
    finally
      w.mouse = was
    end
    wake!()   # the loop may be waiting for input, and this came from no input
  catch err
    # An error mustn't go back into macOS's own code
    @error "Couldn't take a file that an app promised" exception=(err, catch_backtrace())
  end
  nothing
end

# The block that macOS calls as each promised file is written: what's known of it, and its size in bytes
const promise_block = Ref{Tuple{Ptr{Cvoid},Int32,Int32,Ptr{Cvoid},Ptr{Cvoid}}}()
const promise_block_size = Ref((UInt(0), UInt(32)))

"""
The block that macOS calls as each promised file is written. It's made again
each time, as its pointers are those of the process that runs, and a built
app's are those of the process that built it. Each time it's the same.
"""
reader_block() = begin
  global_block = Base.Libc.Libdl.dlsym(Base.Libc.Libdl.dlopen("/usr/lib/libSystem.B.dylib"), :_NSConcreteGlobalBlock)
  promise_block[] = (global_block, Int32(1 << 28), Int32(0), @cfunction(promise_kept, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid})),
                     Base.unsafe_convert(Ptr{Cvoid}, promise_block_size))
  Base.unsafe_convert(Ptr{Cvoid}, promise_block)
end

"""
macOS calls this on the window's view as a drag comes onto it. GLFW's answer
is the generic operation. An app that only lets what it drags be copied, as
Photos does, gets the answer copy, so that the drop isn't refused.
"""
drag_entered(self::Ptr{Cvoid}, cmd::Ptr{Cvoid}, sender::Ptr{Cvoid})::UInt =
  drag_answer(ccall((:objc_msgSend, libobjc), UInt, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), self, sel(GLFW_ENTER), sender),
              get_value(UInt, sender, "draggingSourceOperationMask"))

"The operation that the window answers for a drag: GLFW's answer `op`, unless the app that drags doesn't allow it and allows a copy"
drag_answer(op, allowed) = op & allowed == 0 && allowed & copy_operation != 0 ? copy_operation : op

"macOS calls this on the window's view when something is dropped on it"
dropped_on(self::Ptr{Cvoid}, cmd::Ptr{Cvoid}, sender::Ptr{Cvoid})::Bool = begin
  try
    ref = get(dropped, msg(self, "window"), nothing)
    w = ref === nothing ? nothing : ref.value
    # Promised files come later. The place of the drop is where the mouse is now.
    w === nothing || with_pool(() -> take_promises!(w, msg(sender, "draggingPasteboard"), cursor_pos(w))) && return true
    path = w === nothing ? nothing : with_pool(() -> dropped_file(msg(sender, "draggingPasteboard")))
    if path !== nothing
      stale!(w)   # the window draws again, as it does after a file is dropped
      invokelatest(onfiledrop, w, [path])
      return true
    end
  catch err
    # An error mustn't go back into macOS's own code
    @error "Couldn't take what was dropped on the window" exception=(err, catch_backtrace())
    return false
  end
  # A file, or a kind of data that this doesn't take, is GLFW's
  ccall((:objc_msgSend, libobjc), Bool, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), self, sel(GLFW_DROP), sender)
end

"""
Put the function at `f` in the place of the method called `name` that the
views of `class` have. The method that was there keeps the name `kept`. It's
false when the class has no such method.
"""
swap_method!(class, name, kept, f) = begin
  method = ccall((:class_getInstanceMethod, libobjc), Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), class, sel(name))
  method == C_NULL && return false
  types = ccall((:method_getTypeEncoding, libobjc), Cstring, (Ptr{Cvoid},), method)
  # A name is given only once, and the class outlives this file when the file is loaded again. So the
  # name always means GLFW's method, and never a function that an earlier load put there.
  ccall((:class_addMethod, libobjc), Bool, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Cstring), class, sel(kept),
        ccall((:method_getImplementation, libobjc), Ptr{Cvoid}, (Ptr{Cvoid},), method), types)
  ccall((:class_replaceMethod, libobjc), Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Cstring), class, sel(name), f, types)
  true
end

"""
Put `dropped_on` in the place of the method that the views of `class` have for
a drop, and `drag_entered` in the place of the one for a drag that comes onto
the view. The methods that were there keep the names in `GLFW_DROP` and
`GLFW_ENTER`. It's false when the class has no method for a drop.
"""
swap_drop!(class) = begin
  swap_method!(class, "performDragOperation:", GLFW_DROP, @cfunction(dropped_on, Bool, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}))) || return false
  swap_method!(class, "draggingEntered:", GLFW_ENTER, @cfunction(drag_entered, UInt, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid})))
  true
end

"True when the pasteboard `board` holds any non-file data listed in `DROPPED_DATA`"
has_dropped_data(board) = any(((kind, _),) -> holds(board, kind), DROPPED_DATA)

"The UTI strings accepted by `NSFilePromiseReceiver`"
promise_drag_types() = with_pool() do
  out = String[]
  arr = msg(cls("NSFilePromiseReceiver"), "readableDraggedTypes")
  arr == C_NULL && return out
  n = Int(get_value(UInt, arr, "count"))
  for i in 0:n-1
    item = ccall((:objc_msgSend, libobjc), Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, UInt), arr, sel("objectAtIndex:"), UInt(i))
    item == C_NULL || push!(out, jstring(item))
  end
  out
end

"Native macOS drag-enter handler installed via `MiniFB.set_drag_handler!`"
native_drag_enter(win::Ptr{Cvoid}, sender::Ptr{Cvoid}) = begin
  (win == C_NULL || sender == C_NULL) && return UInt64(0)
  with_pool() do
    board = msg(sender, "draggingPasteboard")
    board == C_NULL && return UInt64(0)
    ref = get(dropped, win, nothing)
    w = ref === nothing ? nothing : ref.value
    if w !== nothing && (promises(board) != C_NULL || has_dropped_data(board))
      return UInt64(copy_operation)
    end
    holds(board, "public.file-url") ? UInt64(copy_operation) : UInt64(0)
  end
end

"Native macOS drop handler installed via `MiniFB.set_drag_handler!`; returns `false` for normal Finder file URLs"
native_drag_drop(win::Ptr{Cvoid}, sender::Ptr{Cvoid}) = begin
  (win == C_NULL || sender == C_NULL) && return false
  try
    ref = get(dropped, win, nothing)
    w = ref === nothing ? nothing : ref.value
    w === nothing && return false
    path = with_pool() do
      board = msg(sender, "draggingPasteboard")
      board == C_NULL && return nothing
      take_promises!(w, board, cursor_pos(w)) && return true
      dropped_file(board)
    end
    path === true && return true
    if path !== nothing
      stale!(w)
      invokelatest(onfiledrop, w, [path])
      return true
    end
  catch err
    @error "Couldn't take what was dropped on the window" exception=(err, catch_backtrace())
  end
  false
end

"""
Have the window take a drop that holds data and no file, like a contact from
the Contacts app, or a file that an app promises, like a photo from Photos.
`onfiledrop` then gets the path of a file that keeps the data, or of the
file that the app wrote. Call it once the window is open.
"""
watch_drops!(w::AbstractWindow) = begin
  (Sys.isapple() && isopen(w)) || return w
  win = nswindow(w)
  if backend_name() === :macos
    types = vcat(String[kind for (kind, _) in DROPPED_DATA], promise_drag_types())
    register_drag_types!(w, types)
    set_drag_handler!(native_drag_enter, native_drag_drop)
  else
    with_pool() do
      view = msg(win, "contentView")
      swap_drop!(ccall((:object_getClass, libobjc), Ptr{Cvoid}, (Ptr{Cvoid},), view)) || return
      # The view takes what it took before, these kinds of data, and promises of files
      kinds = msg(cls("NSMutableArray"), "arrayWithArray:", msg(view, "registeredDraggedTypes"))
      foreach(((kind, _),) -> msg(kinds, "addObject:", nsstring(kind)), DROPPED_DATA)
      msg(kinds, "addObjectsFromArray:", msg(cls("NSFilePromiseReceiver"), "readableDraggedTypes"))
      msg(view, "registerForDraggedTypes:", kinds)
    end
  end
  filter!(p -> p.second.value !== nothing, dropped)   # windows that have gone
  dropped[win] = WeakRef(w)
  w
end

export fills_screen, fill_screen!, hide_titlebar!, place_window_buttons!, fade_window_buttons!, drag_window!, dark_mode, set_dark!, colour_titlebar!, system_menu, onpinch, watch_pinch!, watch_swipes!, swipe_button, click_button!, watch_drops!, scrolled_by_wheel
