# Tests for the web view: form.jl, files.jl and browser.jl, and
# what live.jl does for a page that scrolls and takes the keyboard. Run them
# with `julia -O0 --project=. Interface/Web/browser_test.jl`. They ask the web for
# nothing: a function of the test stands in for `curl`. Set `UI_SHOTS` to
# a folder, and they save pictures of the window there.

@use Test: @test, @testset
@use "github.com/jkroso/MiniFB.jl" Window Keys KeyPress KeyRelease Typed onkey ontype onscroll
@use "github.com/jkroso/Font.jl/units" px
@use "../../main" padding background border shadow Shadow BorderSide BorderStyle Radius rgb pt mm px Container Box Stack Column Row Scroll ScrollbarMode scroll_into_view! Image Wedge Text TextAlign width height GrowType Alignment radius rect clipboard popups frame save_png
@use "../testing" click! move! press! type! holding pixels
@use "./app_name" APP
@use "./dom" document Element attr
@use "./form" => Forms
@use "./files" => Fetch
@use "./url" file_url
@use "./live" => Live
@use "./browser" Browser go! back! forward! reload! can_back can_forward loading scroll!
@use "./browser" => Browsers
@use "./select" => Select
@use "./video" => Film

# ⌘ on a Mac and Ctrl elsewhere, and the key that goes by words
const CMD = Sys.isapple() ? Keys.cmd : Keys.ctrl
const BY_WORDS = Sys.isapple() ? Keys.opt : Keys.ctrl

"Save a picture of the window `w` in the folder that `UI_SHOTS` names, if it names one"
shot(w, name) = haskey(ENV, "UI_SHOTS") && save_png(joinpath(ENV["UI_SHOTS"], endswith(name, ".png") ? name : name * ".png"), w)

"The first element of `doc` whose `id` is `id`"
byid(doc, id) = only(Forms.under(e -> attr(e, "id") == id, doc.root))

"""
A stand-in for `curl`: `site` has the kind and the text of the file at each
address. An address in `held` doesn't come until it's taken out of `held`.
`asked` lists each address that was asked for.
"""
fake(site; held=Set{String}(), asked=String[], shared=Dict{String,String}(), moved=Dict{String,String}()) = (address, file, about) -> begin
  push!(asked, address)
  () -> begin
    address in held && return false
    isfile(about) && return true
    to = get(moved, address, address)
    haskey(site, to) || return (write(about, "$to\n\n\n"); true)
    kind, body = site[to]
    write(file, body)
    write(about, "$to\n$kind\n$(get(shared, to, ""))\n")
    true
  end
end

@testset "what a form sends" begin
  doc = document("""<form id=f action="/search" method=GET>
    <input name=q value="julia lang & more"><input type=checkbox name=exact checked><input type=checkbox name=old value=1>
    <input type=radio name=sort value=new><input type=radio name=sort value=top checked>
    <select name=in><option value=docs>Docs<option value=blog selected>Blog</select>
    <textarea name=note>two
lines</textarea><input name=off value=x disabled><input value="no name">
    <button id=go name=by value=button>Go</button><input type=submit id=other name=by value=other></form>
    <form id=p method=post action="save"><input name=a value=1></form>""")
  f = byid(doc, "f")
  @test Forms.sent(f; base="https://example.com/dir/page?old=1#top") ==
    ("get", "https://example.com/search?q=julia+lang+%26+more&exact=on&sort=top&in=blog&note=two%0Alines")
  # Only the button that sent the form sends its own name
  @test endswith(Forms.sent(f, byid(doc, "go"); base="https://example.com/")[2], "&by=button")
  @test endswith(Forms.sent(f, byid(doc, "other"); base="https://example.com/")[2], "&by=other")
  @test Forms.sent(byid(doc, "p"); base="https://example.com/dir/page") == ("post", "https://example.com/dir/save")
  # A form with no address sends to its own page
  @test Forms.sent(document("<form id=f><input name=a value=b></form>") |> d -> byid(d, "f"); base="https://example.com/x?y=1") == ("get", "https://example.com/x?a=b")
  # A click changes a tick box, and chooses one round button of a set
  box, new, top = Forms.under(e -> attr(e, "name") == "exact", f)[1], Forms.under(e -> attr(e, "value") == "new", f)[1], Forms.under(e -> attr(e, "value") == "top", f)[1]
  @test Forms.tick!(box) && !haskey(box.attrs, "checked") && Forms.tick!(box) && haskey(box.attrs, "checked")
  @test Forms.tick!(new) && haskey(new.attrs, "checked") && !haskey(top.attrs, "checked") && !Forms.tick!(new)
  # What takes text from the keyboard
  @test Forms.typed(Forms.under(e -> attr(e, "name") == "q", f)[1]) && Forms.typed(Forms.under(e -> e.tag == "textarea", f)[1])
  @test !Forms.typed(box) && !Forms.typed(Forms.under(e -> attr(e, "name") == "off", f)[1]) && !Forms.typed(byid(doc, "go"))
  area = Forms.under(e -> e.tag == "textarea", f)[1]
  @test Forms.value(area) == "two\nlines" && Forms.value(Forms.value!(area, "one")) == "one" && Forms.value(Forms.value!(area, "")) == ""
end

@testset "files from the web" begin
  site = Dict("https://example.com/" => ("text/html; charset=utf-8", "<p>home</p>"), "https://example.com/a.css" => ("text/css", "p { color: red }"),
              "https://example.com/latin" => ("text/plain; charset=iso-8859-1", UInt8[0x63, 0x61, 0x66, 0xe9]),
              "https://other.org/open.json" => ("application/json", "{}"), "https://other.org/shut.json" => ("application/json", "{}"))
  held, asked = Set(["https://example.com/a.css"]), String[]
  f = Fetch.Files(getter=fake(site; held, asked, shared=Dict("https://other.org/open.json" => "*"), moved=Dict("http://example.com/old" => "https://example.com/")))
  @test Fetch.state(f, "https://example.com/") == :none
  Fetch.ask!(f, "https://example.com/#top")
  @test Fetch.state(f, "https://example.com/") == :there && f.landed == 1
  got = Fetch.file(f, "https://example.com/")
  @test got.type == "text/html" && got.charset == "utf-8" && Fetch.text(got) == "<p>home</p>" && got.address == "https://example.com/"
  # A file is asked for once, and one that's on its way is `:waiting` to a page
  load = Fetch.loader(f, "https://example.com/")
  @test load("https://example.com/a.css") === :waiting && load("https://example.com/a.css") === :waiting && Fetch.coming(f) == 1
  @test count(==("https://example.com/a.css"), asked) == 1
  delete!(held, "https://example.com/a.css")
  @test String(load("https://example.com/a.css")) == "p { color: red }" && Fetch.coming(f) == 0 && f.landed == 2
  # One that the site doesn't have couldn't be had, and so is an address that's no web address
  @test load("https://example.com/none") === nothing && Fetch.state(f, "https://example.com/none") == :failed
  @test load("ftp://example.com/x") === nothing && load("") === nothing
  # A page that the site moved says where it ended up
  Fetch.ask!(f, "http://example.com/old")
  @test Fetch.file(f, "http://example.com/old").address == "https://example.com/"
  # Text that isn't in UTF-8
  load("https://example.com/latin")
  @test Fetch.text(Fetch.file(f, "https://example.com/latin")) == "café"
  # All 17 Windows-1252 characters outside the common quotes and dashes
  extra = UInt8[0x82, 0x83, 0x84, 0x86, 0x87, 0x88, 0x89, 0x8a, 0x8b, 0x8c, 0x8e, 0x98, 0x9a, 0x9b, 0x9c, 0x9e, 0x9f]
  @test Fetch.text(extra, "windows-1252") == "‚ƒ„†‡ˆ‰Š‹ŒŽ˜š›œžŸ" && Fetch.text(extra, "iso-8859-1") == "‚ƒ„†‡ˆ‰Š‹ŒŽ˜š›œžŸ"
  # A page from the web gets no file of this computer. A page that's such a file does.
  mktempdir() do dir
    note = joinpath(dir, "note.txt")
    write(note, "private")
    @test load(note) === nothing && load(file_url(note)) === nothing
    here = Fetch.loader(f, file_url(joinpath(dir, "page.html")))
    @test String(here(file_url(note))) == "private" && String(here(note)) == "private"
    @test String(copy(here(file_url(note) * "?v=2"))) == "private"
    @test String(copy(here(file_url(note) * "?v=2#top"))) == "private"
    @test Fetch.path(file_url(note) * "#top") == note
    @test Fetch.path(file_url(dir) * "/why%3F.txt?v=2") == joinpath(dir, "why?.txt")
    @test Fetch.readable(f, note, joinpath(dir, "page.html")) && !Fetch.readable(f, note, "https://example.com/")
  end
  # A script reads the files of its page's own site, and another site's only when that site says so
  foreach(load, ("https://other.org/open.json", "https://other.org/shut.json"))
  @test Fetch.readable(f, "https://example.com/a.css", "https://example.com/page")
  @test Fetch.readable(f, "https://other.org/open.json", "https://example.com/page") && !Fetch.readable(f, "https://other.org/shut.json", "https://example.com/page")
  # With no web to ask, a file that isn't here couldn't be had
  off = Fetch.Files(getter=fake(site), online=() -> false)
  @test Fetch.loader(off, "https://example.com/")("https://example.com/") === nothing
  # No more than eight files come at a time, and the rest wait their turn
  many = ["https://example.com/n$i" for i in 1:12]
  slow, started = Set(many), String[]
  g = Fetch.Files(getter=fake(Dict(a => ("text/plain", "x") for a in many); held=slow, asked=started))
  foreach(a -> Fetch.ask!(g, a), many)
  @test started == many[1:8] && Fetch.coming(g) == 12 && Fetch.state(g, many[12]) == :coming
  delete!(slow, many[1])
  @test Fetch.state(g, many[1]) == :there && started == many[1:9]
  empty!(slow)
  while Fetch.coming(g) > 0 end
  @test started == many && all(a -> Fetch.state(g, a) == :there, many) && g.running == 0
  # Everything is asked for again after `forget!`
  Fetch.forget!(f)
  @test Fetch.state(f, "https://example.com/") == :none && f.held == 0
end

@testset "files kept on the disk" begin
  # A stand-in for sites that say how long each file stays fresh, and that send nothing (304) when asked with the file's ETag
  site = Dict("https://cdn.example.com/lib.js" => ("max-age=31536000, immutable", "\"v1\"", "lib"),
              "https://example.com/" => ("no-cache", "\"p1\"", "<p>home</p>"),
              "https://example.com/secret" => ("no-store", "", "secret"),
              "https://example.com/plain" => ("", "", "plain"))
  asked, sent, down = String[], Dict{String,Vector{String}}(), Ref(false)
  server(address, file, about; headers=String[]) = begin
    push!(asked, address)
    sent[address] = headers
    down[] && return () -> true
    control, tag, body = site[address]
    same = !isempty(tag) && "If-None-Match: $tag" in headers
    same || write(file, body)
    write(about, "$address\ntext/plain\n\n$(same ? 304 : 200)\n$control\n\n\n$tag\n\n\n")
    () -> true
  end
  settled(f) = while Fetch.coming(f) > 0 end
  bytes(f, address) = String(copy(Fetch.file(f, address).bytes))
  mktempdir() do dir
    f = Fetch.Files(getter=server, cache=dir)
    foreach(a -> Fetch.ask!(f, a), keys(site))
    settled(f)
    @test length(asked) == 4 && all(isempty, values(sent))
    # A kept file that's fresh is read from the disk, with no request
    g = Fetch.Files(getter=server, cache=dir)
    empty!(asked)
    Fetch.ask!(g, "https://cdn.example.com/lib.js")
    @test isempty(asked) && Fetch.state(g, "https://cdn.example.com/lib.js") == :there && bytes(g, "https://cdn.example.com/lib.js") == "lib"
    # One that the site says to check each time is asked for with its ETag, and the site's "not changed" gives the kept copy
    Fetch.ask!(g, "https://example.com/")
    settled(g)
    @test asked == ["https://example.com/"] && sent["https://example.com/"] == ["If-None-Match: \"p1\""] && bytes(g, "https://example.com/") == "<p>home</p>"
    # What the site says not to keep isn't kept, nor is what's stale at once with nothing to check it with
    @test Fetch.kept(dir, "https://example.com/secret") === nothing && Fetch.kept(dir, "https://example.com/plain") === nothing
    # A reload checks even a fresh file with its site
    empty!(asked)
    Fetch.forget!(g; again=true)
    Fetch.ask!(g, "https://cdn.example.com/lib.js")
    settled(g)
    @test asked == ["https://cdn.example.com/lib.js"] && sent["https://cdn.example.com/lib.js"] == ["If-None-Match: \"v1\""] && bytes(g, "https://cdn.example.com/lib.js") == "lib"
    # A hard reload bypasses the disk cache unconditionally (no ETag), fetches fresh, and overwrites the disk cache
    site["https://cdn.example.com/lib.js"] = ("max-age=31536000, immutable", "\"v1\"", "lib2")
    empty!(asked)
    Fetch.forget!(g; hard=true)
    Fetch.ask!(g, "https://cdn.example.com/lib.js")
    settled(g)
    @test asked == ["https://cdn.example.com/lib.js"] && sent["https://cdn.example.com/lib.js"] == ["Cache-Control: no-cache"] && bytes(g, "https://cdn.example.com/lib.js") == "lib2"
    # A fresh reader now gets the overwritten copy straight from the disk cache with no request
    g2 = Fetch.Files(getter=server, cache=dir)
    empty!(asked)
    Fetch.ask!(g2, "https://cdn.example.com/lib.js")
    @test isempty(asked) && bytes(g2, "https://cdn.example.com/lib.js") == "lib2"
    # If the site now says no-store, a hard reload removes the old disk cache entry
    site["https://cdn.example.com/lib.js"] = ("no-store", "", "lib3")
    Fetch.forget!(g; hard=true)
    Fetch.ask!(g, "https://cdn.example.com/lib.js")
    settled(g)
    @test bytes(g, "https://cdn.example.com/lib.js") == "lib3" && Fetch.kept(dir, "https://cdn.example.com/lib.js") === nothing
    # A site that doesn't answer gives the kept copy
    down[] = true
    h = Fetch.Files(getter=server, cache=dir)
    Fetch.ask!(h, "https://example.com/")
    settled(h)
    @test bytes(h, "https://example.com/") == "<p>home</p>"
  end
  # Only curl keeps files: a test's own getter keeps none
  @test Fetch.Files(getter=server).cache == "" && Fetch.Files().cache == Fetch.cache_folder()
  # How long a file stays fresh, by what its site says
  @test Fetch.freshness("max-age=600", "", "", "", "100", 1000.0) == 1500.0 && Fetch.freshness("no-store", "", "", "", "", 1000.0) === nothing
  @test Fetch.freshness("", "Thu, 01 Jan 1970 01:00:00 GMT", "Thu, 01 Jan 1970 00:00:00 GMT", "", "", 1000.0) == 4600.0
  @test Fetch.freshness("", "0", "", "", "", 1000.0) == 1000.0 && Fetch.freshness("private, no-cache", "", "", "", "", 1000.0) == 1000.0
  # A tenth of the time since the file last changed, when the site says nothing more
  @test Fetch.freshness("", "", "Thu, 11 Jan 1970 00:00:00 GMT", "Thu, 01 Jan 1970 00:00:00 GMT", "", 1000.0) == 1000.0 + 86400
end

@testset "a page that scrolls, goes somewhere and waits for files" begin
  went, files = String[], Dict{String,Any}("https://example.com/dir/late.js" => :waiting, "https://example.com/dir/data.json" => :waiting,
                                           "https://other.org/secret.json" => "{\"secret\":1}")
  html = """<!DOCTYPE html><body style="margin:0"><div id=a style="height:1000px"></div><div id=b style="height:1000px"></div>
    <form id=f action="/find"><input id=q name=q value=""><button id=go>Go</button></form>
    <form id=stay action="/nowhere"><input name=x value=1></form>
    <script>
      var heard = [], got = null, late = 0
      addEventListener('scroll', () => heard.push('scroll ' + scrollY))
      document.getElementById('stay').addEventListener('submit', e => { e.preventDefault(); heard.push('stayed') })
      document.getElementById('q').addEventListener('input', e => heard.push('input ' + e.target.value))
      document.addEventListener('keydown', e => { heard.push('key ' + e.key + ' ' + e.keyCode); if (e.key === 'x') e.preventDefault() })
      fetch('data.json').then(r => r.json()).then(j => { got = j.n })
      var blocked = null
      fetch('https://other.org/secret.json').then(r => r.text()).then(t => { blocked = t }, e => { blocked = 'refused' })
      var s = document.createElement('script'); s.src = 'late.js'; document.body.appendChild(s)
    </script></body>"""
  l = Live.live(html; wide=400, high=300, base="https://example.com/dir/page", load=address -> get(files, address, nothing), go=address -> push!(went, address),
                allowed=address -> startswith(address, "https://example.com/"))
  js(code) = Live.evaluate(l, code)
  # The window scrolls as far as the page goes, and a script hears of it and reads how far
  @test Live.page!(l).tall > 2000 && Live.scroll!(l, 500) == 500 && l.scroll == 500
  @test js("scrollY") == 500 && js("pageYOffset + document.documentElement.scrollTop") == 1000 && js("heard.join()") == "scroll 500"
  @test Live.scroll!(l, 99999) == Live.page!(l).tall - 300 && Live.scroll!(l, -5) == 0
  # An element's rectangle is from the top of the window, and its place on the page stays
  Live.scroll!(l, 400)
  @test js("document.getElementById('b').getBoundingClientRect().top") == 600 && js("document.getElementById('b').offsetTop") == 1000
  @test js("document.elementFromPoint(10, 700).id") == "b"
  # A script scrolls the page
  js("scrollTo(0, 120)")
  @test l.scroll == 120
  js("scrollBy({top: 30}); document.getElementById('b').scrollIntoView()")
  @test l.scroll == 1000
  js("window.scrollTo({top: 0})")
  @test l.scroll == 0
  # A script that sets where the page is asks to go there, and so does a form that's sent
  js("location.href = '/other?x=1'")
  @test went == ["https://example.com/other?x=1"]
  f, q = byid(l.doc, "f"), byid(l.doc, "q")
  Live.input!(l, q, "julia set")
  @test attr(q, "value") == "julia set" && js("heard[heard.length - 1]") == "input julia set"
  Live.submit!(l, f)
  @test went[end] == "https://example.com/find?q=julia+set"
  js("document.getElementById('go').click()")
  @test length(went) == 3 && went[end] == "https://example.com/find?q=julia+set"
  # A form whose script says to do no more goes nowhere
  Live.submit!(l, byid(l.doc, "stay"))
  @test length(went) == 3 && js("heard[heard.length - 1]") == "stayed"
  js("document.getElementById('stay').submit()")
  @test went[end] == "https://example.com/nowhere?x=1"
  # The keyboard: the field that has it hears the keys, and a script can say to do no more with one
  @test Live.focus!(l, q) === q && js("document.activeElement.id") == "q"
  @test Live.key!(l, "keydown", "Enter") && js("heard[heard.length - 1]") == "key Enter 13"
  @test !Live.key!(l, "keydown", "x")
  js("document.getElementById('go').focus()")
  @test l.focused === byid(l.doc, "go")
  @test Live.focus!(l, nothing) === nothing && js("document.activeElement === document.body")
  # A file that's on its way: the script that asked for it goes on once it has come
  @test js("got") === nothing && js("late") == 0 && Live.waiting(l) !== nothing
  Live.step!(l)
  @test js("got") === nothing && js("late") == 0
  files["https://example.com/dir/data.json"] = "{\"n\": 7}"
  files["https://example.com/dir/late.js"] = "late = 1"
  Live.step!(l); Live.step!(l)
  @test js("got") == 7 && js("late") == 1
  # A script doesn't read what its page isn't allowed to
  @test js("blocked") == "refused"
  close(l)
end

const HOME = """<!DOCTYPE html><title>Home &amp; garden</title><link rel=stylesheet href="look.css"><script src="count.js"></script>
  <body style="margin:0;font:16px/20px Helvetica">
  <a id=next href="/next" style="display:block;height:40px">Next page</a>
  <a id=down href="#low" style="display:block;height:40px">Further down</a>
  <a id=mail href="mailto:jake@example.com" style="display:block;height:40px">Write</a>
  <form action="/find" style="margin:0;height:40px"><input id=q name=q style="width:200px;height:20px;margin:0;font:16px/20px Helvetica">
    <input type=checkbox id=tick name=exact style="margin:0"></form>
  <select id=pick style="display:block;height:20px;margin:0"><option>One<option>Two<option>Three</select>
  <div style="height:1500px"></div><p id=low style="margin:0">The foot</p>
  <script>var ticks = 0; document.getElementById('tick').addEventListener('change', () => ticks++)</script></body>"""

@testset "a web view in a window" begin
  site = Dict("https://example.com/" => ("text/html", HOME), "https://example.com/look.css" => ("text/css", "a { color: rgb(200, 0, 0) }"),
              "https://example.com/count.js" => ("text/javascript", "var counted = 1"),
              "https://example.com/next" => ("text/html", "<title>Next</title><body style='margin:0'><p>The next page</p><img src='dot.png'>"),
              "https://example.com/find?q=snow+day&exact=on" => ("text/html", "<title>Found</title><p>Found it</p>"),
              "https://example.com/plain.txt" => ("text/plain", "just <text>"))
  held, asked, opened = Set(["https://example.com/look.css"]), String[], String[]
  b = Browser(address="example.com", wide=500px, high=300px, files=Fetch.Files(getter=fake(site; held, asked)), open=url -> push!(opened, url))
  w = Window(b, size=(500px, 300px))
  frame(w)
  # The page waits for its sheet before it shows
  @test loading(b) && b.shown == "" && asked == ["https://example.com/", "https://example.com/look.css", "https://example.com/count.js"]
  frame(w)
  @test loading(b)
  delete!(held, "https://example.com/look.css")
  frame(w)
  @test !loading(b) && b.shown == "https://example.com/" && b.title == "Home & garden" && !b.failed
  l = b.view.live
  @test Live.evaluate(l, "counted") == 1 && Live.evaluate(l, "getComputedStyle(document.getElementById('next')).color") == "rgb(200, 0, 0)"
  @test rect(b).width == 500px && rect(b).height == 300px && b.view.page.tall > 1500
  shot(w, "web-browser.png")

  # The wheel and the keys scroll the page
  move!(w, (250px, 150px))
  onscroll(w, typeof(w.mouse)(0px, -2px), true)
  frame(w)
  @test Browsers.scrolled(b) == 60
  click!(w, (250px, 290px))   # a click on no field gives the view the keyboard
  press!(w, Keys.space)
  @test Browsers.scrolled(b) == 60 + 270
  press!(w, Keys._end)
  @test Browsers.scrolled(b) == b.view.page.tall - 300
  press!(w, Keys.home)
  @test Browsers.scrolled(b) == 0

  # A link to a place in the page scrolls there, and a link that's no page goes to `open`
  click!(w, (40px, 60px))
  @test Browsers.scrolled(b) == b.view.page.tall - 300 && b.shown == "https://example.com/" && !loading(b)
  scroll!(b, 0)
  frame(w)
  click!(w, (40px, 100px))
  @test opened == ["mailto:jake@example.com"]

  # A tick box, with the page's script hearing of it
  tick = byid(l.doc, "tick")
  at = Browsers.place(b, tick)
  click!(w, (px(at[1] + at[3] / 2), px(at[2] + at[4] / 2)))
  frame(w)
  @test haskey(tick.attrs, "checked") && Live.evaluate(l, "ticks") == 1

  # A list of choices shows its choices in a menu
  click!(w, (20px, 170px))
  @test length(popups(w)) == 1
  press!(w, Keys.down); press!(w, Keys.down); press!(w, Keys.enter)
  frame(w)
  @test isempty(popups(w)) && Live.evaluate(l, "document.getElementById('pick').value") == "Two"

  # Typing in a field: the caret, a selection, and Return sends the form
  q = byid(l.doc, "q")
  click!(w, (50px, 130px))
  @test Browsers.field(b) === q && Live.evaluate(l, "document.activeElement.id") == "q"
  type!(w, "snow dya")
  @test attr(q, "value") == "snow dya" && b.caret == 8
  press!(w, Keys.backspace); press!(w, Keys.backspace)
  type!(w, "ay")
  @test attr(q, "value") == "snow day"
  press!(w, Keys.left); press!(w, Keys.left, Keys.shft)
  @test (b.caret, b.anchor) == (6, 7)
  press!(w, Keys.a, CMD)
  press!(w, Keys.c, CMD)
  press!(w, Keys.right)
  press!(w, Keys.v, CMD)
  @test attr(q, "value") == "snow daysnow day" && b.caret == 16
  press!(w, Keys.a, CMD)
  type!(w, "snow day")
  @test attr(q, "value") == "snow day"
  shot(w, "web-browser-typing.png")
  # By words: to the start of one going back, and past its end going on
  press!(w, Keys.left, BY_WORDS)
  @test (b.caret, b.anchor) == (5, 5)
  press!(w, Keys.left, BY_WORDS, Keys.shft)
  @test (b.caret, b.anchor) == (0, 5)
  press!(w, Keys.right, BY_WORDS)
  @test (b.caret, b.anchor) == (4, 4)
  press!(w, Keys.backspace, BY_WORDS)
  @test attr(q, "value") == " day" && b.caret == 0
  type!(w, "snow")
  press!(w, Keys.right, BY_WORDS)
  @test attr(q, "value") == "snow day" && b.caret == 8
  # The caret is where the page drew the letters: after the last one, inside the field
  stops = Browsers.caret_stops(b, q)
  @test length(stops) == 9 && issorted(first.(stops)) && 0 < stops[1][1] < stops[end][1] < 210 && 120 <= stops[1][2] < 140
  # A click in the text puts the caret there
  click!(w, (px(stops[4][1] + 1), 130px))
  @test b.caret == 3 && b.anchor == 3
  # Return sends the form, with what the tick box says too
  press!(w, Keys.enter)
  frame(w); frame(w)
  @test b.shown == "https://example.com/find?q=snow+day&exact=on" && b.title == "Found" && Browsers.field(b) === nothing

  # Back and forward
  @test can_back(b) && !can_forward(b)
  back!(b)
  frame(w); frame(w)
  @test b.shown == "https://example.com/" && can_forward(b) && !can_back(b)
  click!(w, (40px, 20px))
  frame(w); frame(w)
  @test b.shown == "https://example.com/next" && b.title == "Next" && b.trail == ["https://example.com/", "https://example.com/next"]
  # The picture that the page names was asked for, and the page was laid out again when it couldn't be had
  @test "https://example.com/dot.png" in asked
  back!(b); frame(w); frame(w)
  forward!(b); frame(w); frame(w)
  @test b.shown == "https://example.com/next"

  # A page that isn't there says so, and a file of text shows as text
  go!(b, "https://example.com/missing")
  frame(w); frame(w)
  @test b.failed && b.shown == "https://example.com/missing" && occursin("didn't come", b.view.html)
  go!(b, "https://example.com/plain.txt")
  frame(w); frame(w)
  @test !b.failed && occursin("just &lt;text&gt;", b.view.html)
  # The page is asked for again when it's loaded again
  n = count(==("https://example.com/plain.txt"), asked)
  reload!(b)
  frame(w); frame(w)
  @test count(==("https://example.com/plain.txt"), asked) == n + 1 && b.shown == "https://example.com/plain.txt"

  # While it isn't active, the page only shows: a click goes nowhere
  go!(b, "https://example.com/")
  frame(w); frame(w)
  b.active = false
  click!(w, (40px, 20px))
  frame(w); frame(w)
  @test b.shown == "https://example.com/" && !loading(b)
  close(w)
end

@testset "a page that's written in place of an address" begin
  mktempdir() do dir
    write(joinpath(dir, "side.js"), "document.getElementById('out').textContent = 'from a file'")
    b = Browser(html="""<body style="margin:0"><p id=out>nothing yet</p><input id=name value="Jake"><script src="side.js"></script></body>""",
                base="file://" * joinpath(dir, "page.html"), wide=300px, high=200px)
    w = Window(b, size=(300px, 200px))
    frame(w); frame(w)
    @test !loading(b) && Live.evaluate(b.view.live, "document.getElementById('out').textContent") == "from a file"
    # With no scripts, a field still takes what's typed
    b.scripts = false
    frame(w)
    @test b.view.live === nothing
    r = Browsers.place(b, only(Forms.under(e -> e.tag == "input", b.view.showing.doc.root)))
    click!(w, (px(r[1] + r[3] - 4), px(r[2] + r[4] / 2)))
    type!(w, "!")
    @test attr(Browsers.field(b), "value") == "Jake!"
    close(w)
  end
end

@testset "a page in dark mode" begin
  # A page that can be dark is dark when the view is, also under its end when it's shorter than the view
  b = Browser(html="""<meta name="color-scheme" content="light dark"><body style="margin:0"><p>short</p></body>""", wide=300px, high=200px, scripts=false)
  w = Window(b, size=(300px, 200px))
  frame(w)
  @test Browsers.under(b) == "white" && b.view.page.list.background == 0
  b.dark = true
  frame(w)
  @test Browsers.under(b) == "#1e1e1e" && b.view.page.list.background == 0xff1e1e1e
  # A page that gives its own background has it under its end
  b.html = """<body style="margin:0;background:#123456"><p>short</p></body>"""
  frame(w); frame(w)
  @test Browsers.under(b) == "#123456"
  close(w)
end

@testset "a video in a frame" begin
  # A script gives the frame its address, as YouTube's own script does. A click on the frame opens the video's page in a browser: the view stays where it is.
  site = Dict("https://example.com/" => ("text/html", """<!DOCTYPE html><body style="margin:0"><iframe id=v width="320" height="180" frameborder="0"></iframe>
    <script>document.getElementById('v').src = 'https://www.youtube.com/embed/abc?enablejsapi=1'</script></body>"""))
  asked, opened = String[], String[]
  b = Browser(address="example.com", wide=500px, high=300px, files=Fetch.Files(getter=fake(site; asked)), open=url -> push!(opened, url))
  w = Window(b, size=(500px, 300px))
  for _ in 1:8
    frame(w)
  end
  @test !loading(b) && "https://www.youtube.com/oembed?format=json&url=https%3A%2F%2Fwww.youtube.com%2Fwatch%3Fv%3Dabc" in asked
  click!(w, (100px, 100px))
  @test opened == ["https://www.youtube.com/watch?v=abc"] && b.shown == "https://example.com/" && !loading(b)
  shot(w, "browser_video.png")
  close(w)
end

@testset "a video that shows its buttons" begin
  # A click on a <video controls> starts it, and a second click stops it, as in a browser. The page is like
  # lexifina.com's: the video shows a poster until it starts, and its big file comes late. The test's
  # video is 64 by 48 and 2 seconds long: red for a second, then blue. The poster is green. It starts again at its end,
  # so that it still plays after a slow run of the test.
  html = """<!DOCTYPE html><body style="margin:0"><video src="/clip.mp4" poster="/poster.svg" controls muted playsinline preload="metadata" loop
    style="display:block;width:320px;height:240px"></video></body>"""
  site = Dict("https://example.com/" => ("text/html", html),
    "https://example.com/clip.mp4" => ("video/mp4", String(read(joinpath(@__DIR__, "test_clip.mp4")))),
    "https://example.com/poster.svg" => ("image/svg+xml", """<svg xmlns="http://www.w3.org/2000/svg" width="64" height="48"><rect width="64" height="48" fill="#0f0"/></svg>"""))
  for scripts in (true, false)
    # The video's file takes a while to come, as a big one does
    held = Set(["https://example.com/clip.mp4"])
    b = Browser(address="example.com", wide=400px, high=300px, scripts=scripts, files=Fetch.Files(getter=fake(site; held)))
    w = Window(b, size=(400px, 300px))
    for _ in 1:8
      frame(w)
    end
    # The colour of the window at a point of the video that the play arrow doesn't cover
    colour() = begin
      path = joinpath(mktempdir(), "video.png")
      save_png(path, w)
      ps = pixels(path)
      k = size(ps, 2) / 400
      p = ps[ceil(Int, 40k), ceil(Int, 40k)]
      (Int(p >> 16 & 0xff), Int(p >> 8 & 0xff), Int(p & 0xff))
    end
    v = Browsers.element(b, 100, 100)
    @test v isa Element && v.tag == "video" && !Film.play(v).going
    c = colour()
    @test c[2] > 200 && max(c[1], c[3]) < 60
    click!(w, (100px, 100px))
    for _ in 1:8
      frame(w)
    end
    # The view lays the page out again for the file that came a quarter of a second after its last layout
    empty!(held)
    for _ in 1:10
      frame(w)
      sleep(0.05)
    end
    c = colour()
    @test Film.play(v).going && c[2] < 60 && max(c[1], c[3]) > 180
    # The page's scripts see the video that plays, and no error
    @test scripts ? Live.evaluate(Browsers.live(b), "(v => [v.paused, v.readyState, v.duration, v.error].join())(document.querySelector('video'))") == "false,4,2," : Browsers.live(b) === nothing
    click!(w, (100px, 100px))
    frame(w)
    @test !Film.play(v).going
    close(w)
  end
end

@testset "selecting the words of a page" begin
  opened = String[]
  b = Browser(html="""<!DOCTYPE html><body style="margin:0;font:16px/20px sans-serif">
    <p style="margin:0">One two three, and <a href="mailto:jake@example.com">a link</a> here.</p><p style="margin:0">A second paragraph</p>
    <input id=q value="in a field" style="margin:0">
    <div style="height:20px;width:120px;overflow:hidden"><p style="margin:0;white-space:nowrap">Cut at the right edge of its box</p><p style="margin:0">Hidden under</p></div>
    <div style="height:600px"></div><p style="margin:0">The end</p></body>""",
    base="https://example.com/", wide=400px, high=200px, open=url -> push!(opened, url))
  w = Window(b, size=(400px, 200px))
  frame(w); frame(w)
  ws = b.view.page.words
  letters = join(String(p.letters) for p in ws)
  # The places before and after the first `words` in the page's words
  around(words) = (r = findfirst(words, letters); (first(r) - 1, last(r)))
  # A point of the window just inside the left of the letter after place `a`, where the page is scrolled to now
  spot(a) = (p = ws[findlast(p -> p.from <= a, ws)]; (px(p.edges[a - p.from + 1] + 1), px(p.top + p.tall / 2 - Browsers.scrolled(b))))
  # Hold the button down at `from`, move to `to`, and let it go there
  drag!(from, to) = begin
    move!(w, from)
    w.keys |= Keys.mouse_left
    onkey(w, KeyPress{Keys.mouse_left}(0, w))
    move!(w, to)
    w.keys ⊻= Keys.mouse_left
    onkey(w, KeyRelease{Keys.mouse_left}(0, w))
    frame(w)
  end

  # A drag over words selects them, and ⌘C copies them
  a, z = around("One two three")
  move!(w, spot(a))
  @test Browsers.cursor(b) == :ibeam
  move!(w, (390px, 150px))
  @test Browsers.cursor(b) == :arrow
  drag!(spot(a), spot(z))
  @test Browsers.selected_words(b) == "One two three" && b.drag == :none && b.down === nothing
  press!(w, Keys.c, CMD)
  @test clipboard(w) == "One two three"
  shot(w, "web-browser-selected.png")
  # A drag that starts on a link selects its words, and doesn't follow it
  drag!(spot(around("a link")[1]), spot(around("a link")[2]))
  @test Browsers.selected_words(b) == "a link" && isempty(opened)
  # A click selects nothing. Two select a word, three its paragraph, and four start again.
  at = spot(around("second")[1] + 2)
  click!(w, at)
  @test Browsers.selected_words(b) == ""
  click!(w, at)
  @test Browsers.selected_words(b) == "second"
  click!(w, at)
  @test Browsers.selected_words(b) == "A second paragraph"
  click!(w, at)
  @test Browsers.selected_words(b) == ""
  # A drag after two clicks selects whole words
  click!(w, spot(a + 1))
  move!(w, spot(a + 1))
  w.keys |= Keys.mouse_left
  onkey(w, KeyPress{Keys.mouse_left}(0, w))
  move!(w, spot(around("three")[1] + 1))
  @test Browsers.selected_words(b) == "One two three"
  w.keys ⊻= Keys.mouse_left
  onkey(w, KeyRelease{Keys.mouse_left}(0, w))
  # A click with ⇧ held moves the end of the selection there
  sleep(0.5)
  click!(w, spot(a))
  click!(w, spot(around("second")[2]), Keys.shft)
  @test Browsers.selected_words(b) == "One two three, and a link here.\nA second"
  # ⌘A selects all of the page's words
  press!(w, Keys.a, CMD)
  @test startswith(Browsers.selected_words(b), "One two") && endswith(Browsers.selected_words(b), "The end")

  # A box that cuts what's in it hides its words. They have no marks where they can't be seen, and the mouse doesn't
  # land on them. A selection over them copies them, as a browser does.
  hid, cut = around("Hidden under"), around("Cut at the right edge of its box")
  @test isempty(Select.marks(ws, hid...))
  m = Select.marks(ws, cut...)
  @test length(m) == 1 && 100 < m[1][1] + m[1][3] <= 120.5
  under = ws[findlast(p -> p.from <= hid[1], ws)]
  @test !(hid[1] < Select.place(ws, 20, under.top + under.tall / 2) < hid[2]) && !Select.over_words(ws, 20, under.top + under.tall / 2)
  @test Select.copied(ws, cut[1], hid[2]) == "Cut at the right edge of its box\nHidden under"

  # A drag below the view scrolls the page, and selects what comes into view. The button can come up where the view doesn't hear it.
  start = around("A second")[1]
  move!(w, spot(start))
  w.keys |= Keys.mouse_left
  onkey(w, KeyPress{Keys.mouse_left}(0, w))
  move!(w, (200px, 260px))
  for _ in 1:12
    sleep(0.03)
    frame(w)
  end
  @test Browsers.scrolled(b) > 100 && Browsers.selection(b)[1] == start && Browsers.selection(b)[2] > around("in a field")[2]
  w.keys ⊻= Keys.mouse_left
  frame(w)
  far = Browsers.scrolled(b)
  frame(w)
  @test b.drag == :none && b.down === nothing && Browsers.scrolled(b) == far
  scroll!(b, 0)
  frame(w)

  # A drag in a field selects its letters, and the page's words are no longer selected
  f = around("in a field")[1]
  drag!(spot(f), spot(f + 4))
  @test Browsers.field(b) !== nothing && (b.anchor, b.caret) == (0, 4) && Browsers.selected_words(b) == ""
  press!(w, Keys.c, CMD)
  @test clipboard(w) == "in a"
  close(w)
end

@testset "a selection of several lines is one shape with round corners" begin
  b = Browser(html="""<!DOCTYPE html><body style="margin:0;background:white;font:16px/30px sans-serif">
    <p style="margin:0;width:150px">One two three four five six seven eight nine ten</p></body>""", wide=300px, high=200px)
  w = Window(b, size=(300px, 200px))
  frame(w); frame(w)
  Browsers.select_all!(b)
  frame(w)
  m = Select.marks(b.view.page.words, Browsers.selection(b)...)
  @test length(m) >= 2
  (x1, y1, _, t1), (_, y2, _, _) = m[1], m[2]
  path = joinpath(mktempdir(), "lines.png")
  save_png(path, w)
  shot(w, "web-browser-selected-lines.png")
  ps = pixels(path)
  k = size(ps, 2) / 300   # the picture's pixels to a px of the window
  colour(x, y) = (p = ps[ceil(Int, y * k), ceil(Int, x * k)]; (Int(p >> 16 & 0xff), Int(p >> 8 & 0xff), Int(p & 0xff)))
  white = (255, 255, 255)
  # The space between the first two lines is filled, so the lines join
  @test y2 > y1 + t1 && colour(x1 + 10, (y1 + t1 + y2) / 2) != white
  # The top left corner is round: its very corner isn't filled, and a little in from it is
  @test colour(x1 + 0.5, y1 + 0.5) == white && colour(x1 + 0.5, y1 + 8) != white
  close(w)
end

@testset "selecting in one column doesn't flicker to the other, and hidden words aren't selected" begin
  b = Browser(html="""<!DOCTYPE html><body style="margin:0;font:16px/28px sans-serif">
    <div style="display:grid;grid-template-columns:180px 180px;gap:40px">
      <div><p style="margin:0">First line of the left column wraps onto several lines here so the mouse crosses the space between them.</p></div>
      <div style="padding-top:14px">
        <p style="margin:0">Visible words on the right hand side staggered against the left.</p>
        <p style="margin:0;visibility:hidden">Invisible text <span style="visibility:visible">shown inside</span></p>
      </div>
    </div></body>""", wide=420px, high=240px)
  w = Window(b, size=(420px, 240px))
  frame(w); frame(w)
  ws = b.view.page.words
  all_text = Select.copied(ws, 0, Select.letter_count(ws))
  # visibility: hidden text is not part of the page's selectable words, while a visibility: visible child is
  @test !occursin("Invisible text", all_text) && occursin("shown inside", all_text)
  left_ws = filter(p -> p.edges[1] < 200, ws)
  @test length(left_ws) >= 3
  left_end = left_ws[end].from + length(left_ws[end].letters)
  x = (left_ws[1].edges[1] + left_ws[1].edges[end]) / 2
  # Sweeping down the left column across every line-height gap never jumps to the right column
  @test all(Select.place(ws, x, y) <= left_end for y in range(left_ws[1].top, left_ws[end].top + left_ws[end].tall, step=1.0))
  close(w)
end

@testset "a game that has the mouse and the keys" begin
  # What a key's code is, wherever the keyboard's layout puts what it types
  @test Live.code_of("w") == "KeyW" && Live.code_of("W") == "KeyW" && Live.code_of("1") == "Digit1" && Live.code_of(" ") == "Space"
  @test Live.code_of("Shift") == "ShiftLeft" && Live.code_of("Enter") == "Enter" && Live.code_of("-") == "Minus" && Live.code_of("é") == ""
  @test Browsers.key_code(Keys.w) == "KeyW" && Browsers.key_code(getproperty(Keys, Symbol("7"))) == "Digit7" && Browsers.key_code(Keys.ctrl) == "ControlLeft"
  @test Browsers.key_name(getproperty(Keys, Symbol("1")), true) == "!" && Browsers.key_name(Keys.slash, false) == "/"

  # A page that turns its view with the mouse and moves with W, A, S and D, as 3D.html in Jake's City folder does
  b = Browser(html="""<body style="margin:0"><canvas id=c width=400 height=300 style="display:block"></canvas><script>
    var heard = [], c = document.getElementById('c')
    c.addEventListener('mousedown', e => { heard.push('down ' + e.button + ' ' + e.buttons); c.requestPointerLock() })
    c.addEventListener('click', () => heard.push('click'))
    document.addEventListener('pointerlockchange', () => heard.push('locked ' + (document.pointerLockElement === c)))
    document.addEventListener('mousemove', e => heard.push('move ' + e.movementX + ' ' + e.movementY + ' ' + (e.target === c)))
    addEventListener('keydown', e => { heard.push('down ' + e.key + ' ' + e.code + ' ' + e.repeat); if (e.code === 'Space') e.preventDefault() })
    addEventListener('keyup', e => heard.push('up ' + e.code))
    c.addEventListener('wheel', e => { heard.push('wheel ' + e.deltaY + ' ' + (e instanceof WheelEvent)); e.preventDefault() }, {passive: false})
    </script></body>""", wide=400px, high=300px)
  w = Window(b, size=(400px, 300px))
  frame(w); frame(w)
  l = b.view.live
  last() = Live.evaluate(l, "heard[heard.length - 1]")
  heard() = Live.evaluate(l, "heard.join('|')")
  forget() = Live.evaluate(l, "heard.length = 0")

  # Before a click, a move of the mouse says how far it went
  move!(w, (100px, 100px))
  move!(w, (110px, 95px))
  @test last() == "move 10 -5 true" && b.locked === nothing

  # A click gives the canvas the mouse to itself, and the pointer is kept in the middle of the view
  forget()
  click!(w, (110px, 95px))
  @test Live.locked(l) && b.locked == (200px, 150px)
  @test endswith(heard(), "|down 0 1|locked true|click")   # the click moves the mouse there first
  # A move says how far the mouse went from there, and nothing else hears it
  forget()
  move!(w, (207px, 147px))
  @test heard() == "move 7 -3 true"
  move!(w, (195px, 150px))
  @test last() == "move -5 0 true"

  # The keys say where they are, whether they go down again as they're held, and ⇧ goes down too
  forget()
  w.keys |= Keys.w
  onkey(w, KeyPress{Keys.w}(0, false, w))
  onkey(w, KeyPress{Keys.w}(0, true, w))
  w.keys ⊻= Keys.w
  onkey(w, KeyRelease{Keys.w}(0, w))
  press!(w, getproperty(Keys, Symbol("1")))
  holding(w, [Keys.shft]) do
    onkey(w, KeyPress{Keys.shft}(0, w))
    onkey(w, KeyRelease{Keys.shft}(0, w))
  end
  press!(w, Keys.space)
  @test heard() == "down w KeyW false|down w KeyW true|up KeyW|down 1 Digit1 false|up Digit1|down Shift ShiftLeft false|up ShiftLeft|down   Space false|up Space"
  # The wheel goes to the canvas, which keeps it from scrolling the page
  forget()
  onscroll(w, typeof(w.mouse)(0px, -2px), true)
  @test heard() == "wheel 60 true" && Browsers.scrolled(b) == 0

  # Esc takes the mouse back, and the page hears that it no longer has it, but not the Esc
  forget()
  press!(w, Keys.escape)
  @test !Live.locked(l)
  @test b.locked === nothing
  @test heard() == "locked false|up Escape"
  # The script can let the mouse go itself, and a view that loses the keyboard takes it back
  click!(w, (200px, 150px))
  @test b.locked !== nothing
  Live.evaluate(l, "document.exitPointerLock()")
  frame(w)
  @test b.locked === nothing && last() == "locked false"
  click!(w, (200px, 150px))
  @test b.locked !== nothing
  w.focus = nothing
  frame(w)
  @test b.locked === nothing && !Live.locked(l)
  close(w)
end

@testset "the middle button of the mouse" begin
  # A 3D view moves what it shows across while the middle button is held. The scripts hear the button, and the
  # page's words aren't selected by it.
  b = Browser(html="""<body style="margin:0"><p>Some words to select</p><script>
    var heard = []
    addEventListener('mousedown', e => heard.push('down ' + e.button + ' ' + e.buttons))
    addEventListener('mousemove', e => heard.push('move ' + e.buttons))
    addEventListener('mouseup', e => heard.push('up ' + e.button + ' ' + e.buttons))
    </script></body>""", wide=400px, high=300px)
  w = Window(b, size=(400px, 300px))
  frame(w); frame(w)
  l = b.view.live
  move!(w, (20px, 10px))
  Live.evaluate(l, "heard.length = 0")
  w.keys |= Keys.mouse_middle
  onkey(w, KeyPress{Keys.mouse_middle}(0, w))
  move!(w, (120px, 10px))
  w.keys ⊻= Keys.mouse_middle
  onkey(w, KeyRelease{Keys.mouse_middle}(0, w))
  @test Live.evaluate(l, "heard.join('|')") == "down 1 4|move 4|up 1 0"
  @test Browsers.selected_words(b) == ""
  close(w)
end

@testset "boxes that stay fixed when the page scrolls" begin
  site = Dict(
    "https://example.com/" => ("text/html", """<!doctype html><body style="margin:0;background:#ffffff">
      <header id=bar style="position:fixed;top:10px;left:0;right:0;height:40px;background:#c02020;z-index:10">
        <button id=btn style="position:absolute;left:10px;top:5px;width:80px;height:30px">Go</button>
        <a id=navlink href="/nav" style="position:absolute;left:110px;top:5px;width:80px;height:30px;display:block">Nav</a>
      </header>
      <div style="height:260px;background:#ffffff"></div>
      <div id=under style="height:80px;background:#20a040;position:relative">
        <button id=underbtn style="position:absolute;left:10px;top:10px;width:80px;height:40px">Under</button>
        <a id=underlink href="/under" style="position:absolute;left:220px;top:10px;width:120px;height:40px;display:block">Under link</a>
      </div>
      <div style="height:1000px;background:#2060c0"></div>
      <script>
        var clicks = []
        document.getElementById('btn').addEventListener('click', () => clicks.push('bar'))
        document.getElementById('underbtn').addEventListener('click', () => clicks.push('under'))
      </script></body>"""),
    "https://example.com/nav" => ("text/html", "<p>nav page</p>"),
    "https://example.com/under" => ("text/html", "<p>under page</p>"),
  )
  b = Browser(files=Fetch.Files(getter=fake(site)), wide=400px, high=300px)
  w = Window(b, size=(400px, 300px))
  go!(b, "https://example.com/")
  frame(w); frame(w)
  l = b.view.live
  @test Live.evaluate(l, "Math.round(document.getElementById('bar').getBoundingClientRect().top)") == 10

  # Scroll down so #under (y=260..340) sits right behind #bar (fixed y=10..50)
  scroll!(b, 250)
  frame(w)
  @test Browsers.scrolled(b) == 250
  # getBoundingClientRect and elementFromPoint keep the fixed bar in the window
  @test Live.evaluate(l, "Math.round(document.getElementById('bar').getBoundingClientRect().top)") == 10
  @test Live.evaluate(l, "document.elementFromPoint(50, 25).id") == "btn"
  @test Live.evaluate(l, "document.elementFromPoint(250, 25).id") == "bar"

  # Clicking the fixed button hits it instead of #underbtn behind it
  click!(w, (50px, 25px))
  @test Live.evaluate(l, "clicks.join(',')") == "bar"

  # Clicking an empty area of the fixed bar does not click through to #underlink behind it
  click!(w, (250px, 25px))
  frame(w)
  @test b.shown == "https://example.com/"

  # Paint draws the fixed red bar at the top of the scrolled viewport, over the green band
  p = b.view.page
  s = Browsers.scrolled(b)
  @test Browsers.Web.Paint.edge_colour(p.list, s) == 0xffffffff   # y=0..10 above the bar is white
  # A fixed header flush with the top edge colours the bar even when the page is scrolled down
  flush = Browsers.Web.page("""<body style="margin:0;background:#ffffff"><header style="position:fixed;top:0;left:0;right:0;height:40px;background:#142846"></header><div style="height:1000px"></div></body>"""; wide=400, high=300)
  @test Browsers.Web.Paint.edge_colour(flush.list, 300) == 0xff142846
  buf = zeros(UInt32, 400, 300)
  info = Ref(Browsers.Skia.sk_image_info_t(C_NULL, Browsers.Skia.SK_COLOR_TYPE_BGRA_8888, Browsers.Skia.SK_ALPHA_TYPE_PREMUL, 400, 300))
  GC.@preserve buf info begin
    surf = Browsers.Skia.sk_surface_make_raster_direct(pointer_from_objref(info), pointer(buf), Csize_t(400 * 4), C_NULL)
    canvas = Browsers.Skia.sk_surface_get_canvas(surf)
    Browsers.Skia.sk_canvas_clear(canvas, 0xffffffff)
    Browsers.Web.draw(canvas, p; y=-s, top=s, bottom=s + 300, scroll=s)
    Browsers.Skia.sk_surface_unref(surf)
  end
  rgb_at(x, y) = (c = buf[x, y]; (Int((c >> 16) & 0xff), Int((c >> 8) & 0xff), Int(c & 0xff)))
  # (250, 25) is inside the fixed red bar; (250, 70) is in the green band just below it
  r1, g1, b1 = rgb_at(250, 25)
  r2, g2, b2 = rgb_at(250, 70)
  @test r1 > 160 && g1 < 60 && b1 < 60
  @test g2 > 130 && r2 < 60

  # Clicking the link inside the fixed bar navigates even while scrolled
  click!(w, (150px, 25px))
  frame(w); frame(w)
  @test b.shown == "https://example.com/nav"
  close(w)
end

@testset "boxes that stick when the page scrolls (position: sticky)" begin
  page_html = """<!DOCTYPE html><body style="margin:0;background:#ffffff;overflow-x:clip">
    <div style="height:60px;background:#eeeeee"></div>
    <div id=rail style="height:600px;position:relative">
      <nav id=toc style="position:sticky;top:20px;width:120px;height:40px;background:#cc2222">
        <a id=toclink href="/section" style="display:block;width:120px;height:40px">Jump</a>
      </nav>
    </div>
    <div id=inner style="height:120px;overflow:auto">
      <div id=innersticky style="position:sticky;top:0px;height:20px;background:#2222cc"></div>
      <div style="height:400px"></div>
    </div>
    <div style="height:800px"></div>
  </body>"""
  site = Dict(
    "https://example.com/" => ("text/html", page_html),
    "https://example.com/section" => ("text/html", "<title>Section</title><p>Arrived</p>"),
  )
  b = Browser(address="https://example.com/", wide=400px, high=300px, files=Fetch.Files(getter=fake(site)))
  w = Window(b, size=(400px, 300px))
  frame(w)
  l = b.view.live
  # At scroll=0, toc sits at its natural y=60
  @test Live.evaluate(l, "Math.round(document.getElementById('toc').getBoundingClientRect().top)") == 60
  # Scroll to 200: toc sticks to top: 20px (despite overflow-x: clip on body)
  scroll!(b, 200)
  frame(w)
  @test Live.evaluate(l, "Math.round(document.getElementById('toc').getBoundingClientRect().top)") == 20
  # Sticky element inside overflow: auto does not detach onto the document viewport
  @test Live.evaluate(l, "Math.round(document.getElementById('innersticky').getBoundingClientRect().top)") == 460
  # Paint draws the red sticky toc at y=20..60 in the scrolled viewport
  p = b.view.page
  s = Browsers.scrolled(b)
  buf = zeros(UInt32, 400, 300)
  info = Ref(Browsers.Skia.sk_image_info_t(C_NULL, Browsers.Skia.SK_COLOR_TYPE_BGRA_8888, Browsers.Skia.SK_ALPHA_TYPE_PREMUL, 400, 300))
  GC.@preserve buf info begin
    surf = Browsers.Skia.sk_surface_make_raster_direct(pointer_from_objref(info), pointer(buf), Csize_t(400 * 4), C_NULL)
    canvas = Browsers.Skia.sk_surface_get_canvas(surf)
    Browsers.Skia.sk_canvas_clear(canvas, 0xffffffff)
    Browsers.Web.draw(canvas, p; y=-s, top=s, bottom=s + 300, scroll=s)
    Browsers.Skia.sk_surface_unref(surf)
  end
  c = buf[50, 35]
  @test Int((c >> 16) & 0xff) > 160 && Int((c >> 8) & 0xff) < 60 && Int(c & 0xff) < 60
  # Scroll past the containing block (#rail ends at y=660): toc clamps at bottom of #rail (660 - 40 - 640 = -20)
  scroll!(b, 640)
  frame(w)
  @test Live.evaluate(l, "Math.round(document.getElementById('toc').getBoundingClientRect().top)") == -20
  # Scroll back to 200 and click the link inside the sticky toc
  scroll!(b, 200)
  frame(w)
  click!(w, (50px, 35px))
  frame(w); frame(w)
  @test b.shown == "https://example.com/section"
  close(w)
end

@testset "cross-origin fetch sends Origin header and respects ACAO" begin
  seen_hdrs = Vector{Vector{String}}()
  getter(address, file, about; headers=String[], method=nothing, body_file=nothing) = begin
    push!(seen_hdrs, copy(headers))
    has_origin = any(h -> lowercase(h) == "origin: https://app.example.com", headers)
    write(file, "{\"ok\":1}")
    acao = has_origin ? "https://app.example.com" : ""
    write(about, "$address\napplication/json\n$acao\n200\n\n\n\n\n\n\n")
    () -> true
  end
  f = Fetch.Files(getter=getter)
  ld = Fetch.loader(f, "https://app.example.com/page")
  res = ld("https://api.other.test/data", String[])
  @test res !== nothing && res.text == "{\"ok\":1}"
  @test any(hs -> "Origin: https://app.example.com" in hs, seen_hdrs)
end

@testset "caret lines up with a field's own text over background content and transforms" begin
  html = """<!DOCTYPE html><body style="margin:0;font:16px/24px sans-serif">
    <div style="margin-top:150px;margin-left:280px;font-size:20px;line-height:28px">Expanding button group subtitle text here<br>Second line of background text behind the modal</div>
    <div id=modal style="position:fixed;top:145px;left:50%;transform:translateX(-50%);width:620px;background:#1a1a1a">
      <div id=panel style="padding:16px 20px;transform:translateY(20px)">
        <input id=q value="some sear" placeholder="Search" style="width:460px;height:18px;font:13px/18px sans-serif;padding:0;border:0">
      </div>
    </div>
    <div style="height:2000px"></div>
    <script>
      window.movePanel = t => { document.getElementById('panel').style.transform = t }
    </script>
  </body>"""
  b = Browser(html=html, wide=1000px, high=800px)
  w = Window(b, size=(1000px, 800px))
  frame(w); frame(w)
  l = b.view.live
  q = byid(l.doc, "q")
  # Caret stops match the input's own word ("some sear"), not the larger background heading behind the fixed modal
  input_word() = only(filter(wd -> String(wd.letters) == "some sear", b.view.page.words))
  iw = input_word()
  stops = Browsers.caret_stops(b, q)
  @test length(stops) == 10
  @test isapprox(stops[1][1], iw.edges[1]; atol=0.5) && isapprox(stops[end][1], iw.edges[end]; atol=0.5)
  @test isapprox(stops[1][2], iw.top; atol=0.5) && isapprox(stops[1][3], iw.tall; atol=0.5)
  # Scrolling the page underneath keeps the fixed input's caret lined up with its own text
  scroll!(b, 600)
  frame(w)
  stops_s = Browsers.caret_stops(b, q)
  @test isapprox(stops_s[1][1], iw.edges[1]; atol=0.5) && isapprox(stops_s[end][1], iw.edges[end]; atol=0.5)
  @test isapprox(stops_s[1][2], iw.top + 600; atol=0.5) && isapprox(stops_s[1][3], iw.tall; atol=0.5)
  # Pure-translate composited transform shifts the field's caret along with it
  scroll!(b, 0)
  frame(w)
  y0 = stops[1][2]
  Live.evaluate(l, "movePanel('translateY(0px)')")
  Browsers.wake!(b); frame(w)
  stops_t = Browsers.caret_stops(b, q)
  @test isapprox(stops_t[1][1], iw.edges[1]; atol=0.5) && isapprox(stops_t[end][1], iw.edges[end]; atol=0.5)
  @test isapprox(stops_t[1][2], y0 - 20; atol=0.5)
  # Non-translate composited transform (scale + translate) refreshes field geometry so the caret stays aligned
  Live.evaluate(l, "movePanel('scale(0.95) translateY(10px)')")
  Browsers.wake!(b); frame(w)
  stops_sc = Browsers.caret_stops(b, q)
  iw_sc = input_word()
  @test isapprox(stops_sc[1][1], iw_sc.edges[1]; atol=0.5) && isapprox(stops_sc[end][1], iw_sc.edges[end]; atol=0.5)
  @test isapprox(stops_sc[1][2], iw_sc.top; atol=0.5) && isapprox(stops_sc[1][3], iw_sc.tall; atol=0.5)
  # Empty input with placeholder uses the placeholder's vertical position, not background text
  Live.evaluate(l, "movePanel('none')")
  Browsers.set!(b, q, "")
  frame(w)
  stops_e = Browsers.caret_stops(b, q)
  ph = only(filter(wd -> String(wd.letters) == "Search", b.view.page.words))
  @test length(stops_e) == 1 && isapprox(stops_e[1][1], ph.edges[1]; atol=0.5)
  @test isapprox(stops_e[1][2], ph.top; atol=0.5) && isapprox(stops_e[1][3], ph.tall; atol=0.5)
  close(w)
end

@testset "blank pages with script errors show a helpful hint" begin
  mktempdir() do dir
    vite = joinpath(dir, "index.html")
    write(vite, """<!doctype html><title>App</title><body><div id="root"></div><script type="module" src="/src/main.tsx"></script></body>""")
    built = joinpath(dir, "dist.html")
    write(built, """<!doctype html><title>App</title><body><div id="root"></div><script type="module" src="/assets/index.js"></script></body>""")
    bare = joinpath(dir, "bare.html")
    write(bare, """<!doctype html><title>App</title><body><div id="root"></div><script type="module">import React from 'react'</script></body>""")
    ok = joinpath(dir, "ok.html")
    write(ok, """<!doctype html><title>OK</title><body><p>Hello world</p></body>""")

    # Local Vite entry HTML: explains it needs a dev server and shows the failed module error
    b = Browser(address=vite, wide=700px, high=420px)
    w = Window(b, size=(700px, 420px))
    frame(w); frame(w)
    @test b.hint !== nothing
    @test b.hint.heading == "This page needs a dev server"
    @test occursin("/src/main.tsx", b.hint.html) && occursin("file:///src/main.tsx", b.hint.html)
    @test !isempty(b.hint.page.words) && Browsers.under(b) == "#fafafa"
    shot(w, "blank-hint-light.png")

    # Dark mode switches the hint palette cleanly
    b.dark = true
    frame(w)
    @test b.hint !== nothing && Browsers.under(b) == "#1c1c1e"
    shot(w, "blank-hint-dark.png")
    b.dark = false

    # Local built HTML with root-relative asset path: explains it needs a web server
    go!(b, built)
    frame(w); frame(w)
    @test b.hint !== nothing && b.hint.heading == "This page needs a web server"
    @test occursin("/assets/index.js", b.hint.html)

    # Local HTML importing a bare package name: explains it needs a dev server
    go!(b, bare)
    frame(w); frame(w)
    @test b.hint !== nothing && b.hint.heading == "This page needs a dev server"
    @test occursin("import map", b.hint.html)

    # Navigating to a working page clears the hint
    go!(b, ok)
    frame(w); frame(w)
    @test b.hint === nothing
    close(w)
  end

  # Generic blank page with runtime error shows the error; once content appears, the hint disappears
  b = Browser(html="""<!doctype html><body><div id="root"></div><script>throw new Error("boom")</script></body>""", wide=600px, high=360px)
  w = Window(b, size=(600px, 360px))
  frame(w); frame(w)
  @test b.hint !== nothing && b.hint.heading == "This page didn't render"
  @test occursin("boom", b.hint.html)
  Live.evaluate(b.view.live, "document.getElementById('root').textContent = 'Loaded'")
  Browsers.wake!(b); frame(w)
  @test b.hint === nothing
  close(w)

  # Non-blank page with a script error does NOT cover the page with a hint
  b2 = Browser(html="""<!doctype html><body><p>Visible content</p><script>throw new Error("boom")</script></body>""", wide=600px, high=360px)
  w2 = Window(b2, size=(600px, 360px))
  frame(w2); frame(w2)
  @test b2.hint === nothing
  close(w2)

  # Intentionally empty page with no script error shows no hint
  b3 = Browser(html="""<!doctype html><body><div id="root"></div><script>window.x = 1</script></body>""", wide=600px, high=360px)
  w3 = Window(b3, size=(600px, 360px))
  frame(w3); frame(w3)
  @test b3.hint === nothing
  close(w3)
end

@testset "an app gives its name to the scripts of a page and to the folder of kept files" begin
  was = APP[]
  try
    for name in ("UI.jl", "Shop")
      APP[] = name
      l = Live.live("<p>x</p>"; wide=300)
      @test Live.evaluate(l, "navigator.userAgent.endsWith('(KHTML, like Gecko) $name')") == true
      # Each system has a folder of its own for what an app can fetch again
      at = Fetch.cache_folder()
      @test splitpath(at)[end-1:end] == (Sys.iswindows() ? ["Caches", "web"] : [name, "web"]) && name in splitpath(at)
      Sys.isapple() && @test at == joinpath(homedir(), "Library", "Caches", name, "web")
    end
  finally
    APP[] = was
  end
end
