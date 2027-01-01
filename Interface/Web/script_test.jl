# Tests for the scripts of a page: jsc.jl, which runs JavaScript with
# JavaScriptCore, script.jl and window.jl, which give a script the
# page, and live.jl, which lays the page out again after a script changes
# it. Run them with `julia -O0 --project=. Interface/Web/script_test.jl`. They use
# the fonts of this Mac and no web.

@use Test: @test, @testset, @test_throws
@use "./jsc" => JS
@use "./dom" => Dom
@use "./script" => Script
@use "./live" => Live
@use "./main" => Web
@use "./video" => Film

"The page that `html` writes, with its scripts run"
running(html; kw...) = Live.live(html; wide=400, kw...)
"What `code` gives in the page of `l`"
js(l, code) = Live.evaluate(l, code)
"The lines that the scripts of `l` printed at `level`"
lines(l, level=:log) = [text for (lv, text) in l.scripts.log if lv == level]

@testset "JavaScript" begin
  c = JS.Context()
  @test JS.evaluate(c, "1 + 2") == 3
  @test JS.evaluate(c, "[1, 'two', null, undefined, true, [3]]") == Any[1.0, "two", nothing, nothing, true, Any[3.0]]
  @test JS.evaluate(c, "'héllo 😀 \\0 end'") == "héllo 😀 \0 end"
  c["double"] = x -> 2x
  @test JS.evaluate(c, "double(4)") == 8
  @test JS.call(c, "double", 5) == 10
  c["things"] = Dict("list" => [1, "a", nothing], "join" => (a, b) -> a * b, "none" => missing)
  @test JS.evaluate(c, "things.join('a', 'b') + things.list.length + (things.list[2] === null) + (things.none === undefined)") == "ab3truetrue"
  @test c["things"]["list"] == Any[1.0, "a", nothing]
  # What a script throws is thrown in Julia, with where it was
  e = try JS.evaluate(c, "\nnull.x"; name="page.js") catch e; e end
  @test e isa JS.ScriptError && occursin("TypeError", e.message) && e.line == 2 && e.file == "page.js"
  # What Julia throws while a script calls it, the script can catch
  c["fail"] = () -> error("no good")
  @test JS.evaluate(c, "try { fail() } catch (e) { 'caught ' + e.message }") == "caught no good"
  # A promise is settled before `evaluate` gives its value back
  JS.evaluate(c, "var settled = 0; Promise.resolve(7).then(v => { settled = v })")
  @test c["settled"] == 7
  # A script that never ends is stopped, and the context goes on
  quick = JS.Context(limit=0.3)
  t = time()
  @test_throws JS.ScriptError JS.evaluate(quick, "while (true) {}")
  @test time() - t < 5
  @test JS.evaluate(quick, "'alive'") == "alive"
  # A Julia function that a script calls can use up the script's time. JavaScriptCore then makes no array for what
  # the function gives back, and the script is stopped. It ended the program when the array was used anyway.
  quick["slow"] = () -> (t = time(); while time() - t < 0.5 end; Any[1, [2, 3]])
  @test_throws JS.ScriptError JS.evaluate(quick, "slow()")
  @test JS.evaluate(quick, "'alive'") == "alive"
  # Each context has memory of its own, which closing it frees. In one shared group, each closed page kept about 1 MB for ever.
  group(x) = ccall((:JSContextGetGroup, JS.LIB), Ptr{Cvoid}, (Ptr{Cvoid},), x.ref)
  @test group(c) != group(quick)
  close(quick)
  # A context that's dropped is closed by the next call from the main task, after Julia frees it
  # The test looks for its own context, by its number. A count of the open contexts would be wrong when tests share a
  # process, since the same call closes the contexts of the pages that earlier tests dropped.
  drop() = (dropped = JS.Context(); JS.evaluate(dropped, "({a: 1})")["a"]; dropped.ref)
  ref = drop()
  @test haskey(JS.CONTEXTS, ref)
  GC.gc(); GC.gc()
  JS.evaluate(c, "1")
  @test !haskey(JS.CONTEXTS, ref) && isempty(JS.DROPPED)
  # In a task with a stack of its own, JavaScriptCore would end the program: it's an error there
  @test_throws TaskFailedException fetch(@async JS.evaluate(c, "1"))
  @test_throws TaskFailedException fetch(@async JS.collect!(c))
  # JavaScriptCore's collector must not scan this thread from a background thread while Julia runs an @async task on a
  # heap stack above the thread's OS stack (where `stackBase - sp` underflows and bmalloc aborts with out-of-memory).
  let stop = Base.Event(), done = Ref(false), ch = Channel{UInt}(1), holders = Task[], worker = nothing
    try
      for _ in 1:200
        t = @async begin
          sp = JS.frame()
          put!(ch, sp)
          if sp > JS.MAIN_HIGH[]
            s = 0
            while !done[]
              for i in 1:1_000_000; s += i end
              yield()
            end
            s
          else
            wait(stop)
          end
        end
        push!(holders, t)
        if take!(ch) > JS.MAIN_HIGH[]
          worker = t
          break
        end
      end
      @test worker !== nothing
      JS.evaluate(c, "var live = []; for (let i = 0; i < 300000; i++) live.push({a: i, b: {c: i}, s: 'x' + i}); live.length")
      cfmode = Sys.isapple() ? unsafe_load(cglobal((:kCFRunLoopDefaultMode, "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"), Ptr{Cvoid})) : C_NULL
      for _ in 1:100
        JS.evaluate(c, "(() => { let a = []; for (let i = 0; i < 50000; i++) a.push({x: i, y: live[i]}); return a.length })()")
        # Pump the main CFRunLoop without blocking (like GLFW.PollEvents) so any enabled JSC GCActivityCallback
        # timer would fire Heap::collectAsync on the background collector thread while the @async task runs.
        Sys.isapple() && ccall((:CFRunLoopRunInMode, "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"), Int32, (Ptr{Cvoid}, Cdouble, UInt8), cfmode, 0.0, 0)
        yield()
      end
      JS.collect!(c)
      Sys.isapple() && for _ in 1:20
        ccall((:CFRunLoopRunInMode, "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"), Int32, (Ptr{Cvoid}, Cdouble, UInt8), cfmode, 0.0, 0)
        yield()
      end
      @test JS.evaluate(c, "live.length") == 300000
    finally
      done[] = true
      notify(stop)
      foreach(wait, holders)
    end
  end
  close(c)
  @test !isopen(c)
  @test_throws ErrorException JS.evaluate(c, "1")
end

@testset "a script reads the page" begin
  l = running("""<!DOCTYPE html><html><head><title>The  title</title></head><body class="a b">
    <div id="main" data-user-name="Jo"><p class="x">One <b>two</b></p><p>Three</p></div><!-- gone --><a href="/next?q=1#top">next</a></body></html>""";
    base="https://example.com/dir/page.html")
  @test js(l, "document.title") == "The title"
  @test js(l, "document.documentElement.tagName + document.body.tagName + document.head.tagName") == "HTMLBODYHEAD"
  @test js(l, "document.getElementById('main').children.length") == 2
  @test js(l, "document.querySelector('#main > p.x b').textContent") == "two"
  @test js(l, "[...document.querySelectorAll('p')].map(p => p.textContent).join('|')") == "One two|Three"
  @test js(l, "document.querySelector('nothing')") === nothing
  @test js(l, "document.getElementsByTagName('p').length + document.getElementsByClassName('x').length") == 3
  @test js(l, "document.querySelector('b').closest('div').id") == "main"
  @test js(l, "document.querySelector('b').matches('p > b')") == true
  @test js(l, "document.querySelector('p').innerHTML") == "One <b>two</b>"
  @test js(l, "document.querySelector('p').outerHTML") == "<p class=\"x\">One <b>two</b></p>"
  @test js(l, "document.getElementById('main').dataset.userName") == "Jo"
  @test js(l, "document.body.classList.contains('b') && !document.body.classList.contains('c')") == true
  # The same node is always the same object, so what a script puts on it stays
  @test js(l, "document.querySelector('p') === document.getElementById('main').firstChild") == true
  @test js(l, "document.querySelector('p').mine = 5; document.getElementById('main').firstElementChild.mine") == 5
  @test js(l, "document.querySelector('b').parentNode.parentNode.parentNode === document.body") == true
  @test js(l, "document.documentElement.parentNode === document && document.parentNode === null") == true
  @test js(l, "var p = document.querySelector('p'); p.nextSibling === p.nextElementSibling && p.previousSibling === null") == true
  @test js(l, "p instanceof HTMLParagraphElement && p instanceof HTMLElement && p instanceof Element && p instanceof Node && p instanceof EventTarget") == true
  @test js(l, "p.nodeType === Node.ELEMENT_NODE && p.firstChild.nodeType === 3 && p.firstChild.data === 'One '") == true
  @test js(l, "document.body.contains(p) && !p.contains(document.body) && p.isConnected") == true
  # Addresses are from the page's own
  @test js(l, "document.querySelector('a').href") == "https://example.com/next?q=1#top"
  @test js(l, "var a = document.querySelector('a'); a.pathname + ' ' + a.search + ' ' + a.hash + ' ' + a.host") == "/next ?q=1 #top example.com"
  @test js(l, "location.href + ' ' + location.origin + ' ' + location.pathname") == "https://example.com/dir/page.html https://example.com /dir/page.html"
  @test js(l, "new URL('../x?a=1&b=two', location.href).searchParams.get('b')") == "two"
  @test js(l, "document.compatMode") == "CSS1Compat"
  close(l)
end

@testset "a script changes the page" begin
  l = running("<!DOCTYPE html><body><ul id=list><li>one</li></ul><p id=p style='color: red'>text</p></body>")
  doc = l.doc
  list = Dom.attr.(filter(c -> c isa Dom.Element, doc.body.children), "id")
  @test list == ["list", "p"]
  ul = doc.body.children[1]
  js(l, "var ul = document.getElementById('list'); var li = document.createElement('li'); li.textContent = 'two'; ul.appendChild(li)")
  @test Dom.text(ul) == "onetwo"
  @test l.scripts.changed
  js(l, "ul.insertBefore(document.createElement('li'), ul.firstChild).innerHTML = '<b>zero</b> &amp; more'")
  @test Dom.text(ul) == "zero & moreonetwo"
  @test ul.children[1].children[1].tag == "b" && ul.children[1].parent === ul
  # A node that's put somewhere else leaves where it was
  js(l, "ul.appendChild(ul.firstChild)")
  @test Dom.text(ul) == "onetwozero & more"
  js(l, "ul.removeChild(ul.lastChild); ul.children[0].remove()")
  @test Dom.text(ul) == "two"
  js(l, "ul.append('a', document.createElement('li'), 'b'); ul.prepend('start')")
  @test js(l, "ul.childNodes.length") == 5 && Dom.text(ul) == "starttwoab"
  js(l, "var f = document.createDocumentFragment(); f.append(document.createElement('li'), document.createElement('li')); ul.replaceChildren(f)")
  @test length(ul.children) == 2 && js(l, "f.childNodes.length") == 0
  js(l, "ul.innerHTML = '<li class=a>1</li><li>2</li>'; ul.lastChild.insertAdjacentHTML('beforebegin', '<li>1.5</li>')")
  @test Dom.text(ul) == "11.52"
  js(l, "ul.firstChild.replaceWith(document.createTextNode('x')); ul.lastChild.before('y'); ul.lastChild.after('z')")
  @test Dom.text(ul) == "x1.5y2z"
  @test js(l, "var copy = ul.cloneNode(true); copy.textContent + (copy.parentNode === null) + (copy !== ul)") == "x1.5y2ztruetrue"
  # The parts of a table are read as in a table
  js(l, "var t = document.createElement('table'); t.innerHTML = '<tr><td>a</td><td>b</td></tr>'; document.body.appendChild(t)")
  @test js(l, "t.querySelectorAll('td').length + t.firstChild.tagName + t.rows.length") == "2TBODY1"
  js(l, "t.rows[0].innerHTML = '<td>only</td>'")
  @test js(l, "t.rows[0].cells.length + t.rows[0].cells[0].textContent") == "1only"
  js(l, "t.remove()")
  # In an <svg>, a tag that ends with `/>` has nothing in it, as when the page is read
  js(l, "var svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg'); document.body.appendChild(svg); svg.innerHTML = '<g><path d=\"M0 0\"/><path d=\"M1 1\"/><circle r=\"2\"/></g><text>hi</text>'")
  @test js(l, "svg.childNodes.length + ' ' + svg.firstChild.childNodes.length + ' ' + (svg.querySelectorAll('path')[1].parentNode === svg.firstChild)") == "2 3 true"
  js(l, "svg.firstChild.innerHTML = '<rect/><rect/>'; svg.lastChild.insertAdjacentHTML('beforebegin', '<line/><line/>')")
  @test js(l, "svg.firstChild.childNodes.length + ' ' + svg.childNodes.length") == "2 4"
  js(l, "svg.remove()")
  # What the tag says
  p = doc.body.children[2]
  js(l, "var p = document.getElementById('p'); p.setAttribute('title', 'T'); p.id = 'q'; p.className = 'one two'; p.classList.add('three'); p.classList.remove('one'); p.classList.toggle('four')")
  @test p.attrs["title"] == "T" && p.attrs["id"] == "q" && p.attrs["class"] == "two three four"
  @test js(l, "p.getAttribute('TITLE') + p.hasAttribute('nope') + p.getAttribute('nope') + p.getAttributeNames().sort().join()") == "Tfalsenullclass,id,style,title"
  js(l, "p.removeAttribute('title'); p.dataset.kind = 'note'; p.hidden = true")
  @test !haskey(p.attrs, "title") && p.attrs["data-kind"] == "note" && haskey(p.attrs, "hidden")
  # The style that its tag writes
  @test js(l, "p.style.color + p.style.length + p.style.backgroundColor") == "red1"
  js(l, "p.style.backgroundColor = 'blue'; p.style.setProperty('margin-top', '4px', 'important'); p.style.color = ''; p.style.setProperty('--gap', '2px')")
  @test p.attrs["style"] == "background-color: blue; margin-top: 4px !important; --gap: 2px;"
  @test js(l, "p.style.marginTop + p.style.getPropertyPriority('margin-top') + p.style.getPropertyValue('--gap') + p.style.cssText.length") == "4pximportant2px63"
  js(l, "p.style.cssText = 'width: 10px'")
  @test p.attrs["style"] == "width: 10px"
  # Text
  js(l, "p.firstChild.data = 'new'; p.firstChild.appendData(' text')")
  @test Dom.text(p) == "new text"
  @test js(l, "var c = document.createComment('note'); p.appendChild(c); p.innerHTML") == "new text<!--note-->"
  @test js(l, "c.nodeType + c.data + p.textContent") == "8notenew text"
  # What the page can't hold is an error that the script can catch
  @test js(l, "try { p.appendChild(document.body) } catch (e) { e.name }") == "HierarchyRequestError"
  @test js(l, "try { p.removeChild(ul) } catch (e) { e.name }") == "NotFoundError"
  @test js(l, "try { document.querySelector('p[') } catch (e) { 'bad selector' }") == "bad selector"
  close(l)
end

@testset "the page's own scripts" begin
  files = Dict("https://example.com/app.js" => "window.fromFile = document.currentScript.src; order.push('file')",
               "https://example.com/data.json" => "{\"n\": 42}")
  l = running("""<!DOCTYPE html><html><head>
    <script>var order = ['head']; var bodyThere = document.body !== null</script>
    <script src="app.js"></script>
    <script type="application/json" id="data">{"kept": true}</script>
    <script type="module">order.push('module')</script>
    <script>this is not JavaScript</script>
    <script>order.push('after the broken one')</script>
    </head><body><p id=out>before</p><noscript><p id=none>No scripts</p></noscript>
    <script>
      document.getElementById('out').textContent = 'written by a script'
      document.addEventListener('DOMContentLoaded', () => order.push('ready ' + document.readyState))
      window.addEventListener('load', () => order.push('load ' + document.readyState))
      window.onload = () => order.push('onload')
      order.push('body ' + document.readyState)
      console.log('hello', 1, [2, 'x'], {a: null})
      fetch('data.json').then(r => r.json()).then(d => { window.fetched = d.n })
      fetch('missing.json').catch(e => { window.failed = e.message })
      var s = document.createElement('script'); s.textContent = "order.push('added')"; document.head.appendChild(s)
    </script></body></html>"""; load=address -> get(files, address, nothing), base="https://example.com/index.html")
  # A module runs after the page's other scripts, and before the page is ready
  @test js(l, "order.join(', ')") == "head, file, after the broken one, body loading, added, module, ready interactive, onload, load complete"
  @test js(l, "bodyThere && fromFile === 'https://example.com/app.js'") == true
  @test js(l, "JSON.parse(document.getElementById('data').textContent).kept") == true
  @test js(l, "fetched + ' ' + failed") == "42 Load failed"
  @test lines(l) == ["hello 1 [2, \"x\"] {a: null}"]
  # The script that couldn't be read is in the log, with its line, and the scripts after it ran
  @test length(lines(l, :error)) == 1 && occursin("SyntaxError", lines(l, :error)[1])
  # The page is laid out as the scripts left it, and what's for a reader with no scripts isn't in it
  p = Live.page!(l)
  words = join(String(w.letters) for w in p.words)
  @test occursin("written by a script", words) && !occursin("before", words) && !occursin("No scripts", words)
  close(l)
end

@testset "timers" begin
  l = running("""<body><p id=out>0</p><script>
    var out = document.getElementById('out'), ran = []
    setTimeout(() => { out.textContent = '1'; ran.push('first') }, 20)
    setTimeout(x => ran.push('with ' + x), 0, 'an argument')
    var again = setInterval(() => { ran.push('again'); if (ran.filter(r => r === 'again').length === 3) clearInterval(again) }, 10)
    var never = setTimeout(() => ran.push('never'), 5); clearTimeout(never)
    requestAnimationFrame(t => ran.push('frame ' + (t >= 0)))
    Promise.resolve().then(() => ran.push('promise'))
    setTimeout(() => { throw new Error('thrown in a timer') }, 0)
  </script></body>""")
  @test js(l, "ran.join()") == "promise"
  @test Live.waiting(l) == 0   # a script waits for the next frame
  p = Live.page!(l)
  @test !l.scripts.changed
  wait = 0.0
  for _ in 1:200
    wait = Live.step!(l)
    wait === nothing && break
    sleep(0.005)
  end
  @test wait === nothing
  @test js(l, "ran.join()") == "promise,frame true,with an argument,again,first,again,again"
  @test any(t -> occursin("thrown in a timer", t), lines(l, :error))
  # A promise that fails, with no script to take the failure, is in the log too
  js(l, "Promise.reject(new Error('lost in a promise')); Promise.reject(new Error('taken')).catch(() => {})")
  @test any(t -> occursin("lost in a promise", t), lines(l, :error)) && !any(t -> occursin("taken", t), lines(l, :error))
  # The timer changed the page, so it's laid out again
  @test l.scripts.changed
  @test Live.page!(l) !== p && join(String(w.letters) for w in Live.page!(l).words) == "1"
  @test Live.page!(l) === Live.page!(l)
  close(l)
end

@testset "events" begin
  l = running("""<!DOCTYPE html><body style="margin: 0">
    <div id=outer style="height: 50px"><a id=link href="https://example.com/" style="display: block; width: 100px; height: 20px">go</a></div>
    <button id=b onclick="heard.push('tag ' + event.type + ' ' + (this === event.target))" style="display: block; height: 30px">press</button>
    <label id=label style="display: block; height: 20px"><input type=checkbox id=tick> tick</label>
    <script>
      var heard = []
      var outer = document.getElementById('outer'), link = document.getElementById('link'), b = document.getElementById('b')
      outer.addEventListener('click', e => heard.push('outer ' + e.target.id + ' ' + e.eventPhase))
      outer.addEventListener('click', e => heard.push('capture ' + e.eventPhase), true)
      link.addEventListener('click', e => { heard.push('link ' + e.clientX + ',' + e.clientY); if (window.stay) e.preventDefault() })
      document.addEventListener('click', e => heard.push('document'))
      window.addEventListener('click', e => heard.push('window ' + (e.currentTarget === window)))
      document.getElementById('tick').addEventListener('change', e => heard.push('ticked ' + e.target.checked))
    </script></body>""")
  # A click goes down to the element under the point and back up
  @test Live.click!(l, 10, 10) == true
  @test js(l, "heard.join('|')") == "capture 1|link 10,10|outer link 3|document|window true"
  # A script can say that the click does no more
  js(l, "heard = []; stay = true")
  @test Live.click!(l, 10, 10) == false
  # Beside the link, only the box round it hears
  js(l, "heard = []")
  @test Live.click!(l, 300, 40) == true
  @test js(l, "heard.join('|')") == "capture 2|outer outer 2|document|window true"
  # A handler in the tag
  js(l, "heard = []")
  Live.click!(l, 10, 60)
  @test js(l, "heard[0]") == "tag click true"
  # A click on a tick box, or on its label, ticks it
  js(l, "heard = []")
  Live.click!(l, 100, 90)
  @test js(l, "heard.join('|') + ' ' + document.getElementById('tick').checked") == "document|window true|ticked true true"
  @test haskey(l.doc.body.children[findfirst(c -> c isa Dom.Element && Dom.attr(c, "id") == "label", l.doc.body.children)].children[1].attrs, "checked")
  # Events that a script makes
  @test js(l, """var got = []
    b.addEventListener('ping', e => got.push(e.detail.n + ' ' + e.bubbles), {once: true})
    b.dispatchEvent(new CustomEvent('ping', {detail: {n: 1}})); b.dispatchEvent(new CustomEvent('ping', {detail: {n: 2}}))
    var f = () => got.push('removed'); b.addEventListener('x', f); b.removeEventListener('x', f); b.dispatchEvent(new Event('x'))
    b.addEventListener('stop', e => { e.stopPropagation(); got.push('stopped') }); document.body.addEventListener('stop', () => got.push('too far'))
    b.dispatchEvent(new Event('stop', {bubbles: true}))
    b.onclick = () => got.push('property'); b.click()
    got.join()""") == "1 false,stopped,property"
  # Global event handler properties read and write without a `window.` prefix
  @test js(l, """got = []
    onresize = () => got.push('resized')
    onresize()
    dispatchEvent(new Event('resize'))
    var same = onresize === window.onresize
    onresize = null;
    [got.join(), same, onresize === null].join('|')""") == "resized,resized|true|true"
  # A script that throws in a listener doesn't stop the others
  js(l, "got = []; b.addEventListener('y', () => { throw new Error('bad listener') }); b.addEventListener('y', () => got.push('second')); b.dispatchEvent(new Event('y'))")
  @test js(l, "got.join()") == "second" && any(t -> occursin("bad listener", t), lines(l, :error))
  close(l)
end

@testset "a script asks where things are" begin
  l = running("""<!DOCTYPE html><body style="margin: 0"><div id=a style="width: 120px; height: 40px; padding: 5px; margin: 10px 0 0 20px; border: 1px solid">a</div>
    <p id=p style="margin: 0">Some <span id=s>words</span> here</p><div id=gone style="display: none">x</div></body>"""; high=300)
  @test js(l, "JSON.stringify(document.getElementById('a').getBoundingClientRect())") == "{\"x\":20,\"y\":10,\"width\":132,\"height\":52,\"left\":20,\"top\":10,\"right\":152,\"bottom\":62}"
  @test js(l, "var a = document.getElementById('a'); [a.offsetWidth, a.offsetHeight, a.offsetLeft, a.offsetTop, a.clientWidth].join()") == "132,52,20,10,132"
  @test js(l, "var r = document.getElementById('s').getBoundingClientRect(), p = document.getElementById('p').getBoundingClientRect(); r.left > 20 && r.width > 20 && r.top >= p.top && r.bottom <= p.bottom && p.top === 62 && p.width === 400") == true
  @test js(l, "document.getElementById('gone').offsetWidth + document.getElementById('gone').getClientRects().length") == 0
  @test js(l, "[innerWidth, innerHeight, document.documentElement.clientWidth].join()") == "400,300,400"
  @test js(l, "document.elementFromPoint(30, 20).id + document.elementFromPoint(5, 70).id") == "ap"
  # The answer is of the page as it is when the script asks
  @test js(l, "a.style.width = '200px'; a.offsetWidth") == 212
  @test js(l, "var n = document.createElement('div'); n.style.height = '30px'; document.body.insertBefore(n, a); a.getBoundingClientRect().top") == 40
  # What the page's CSS gives
  @test js(l, "var c = getComputedStyle(a); [c.display, c.width, c.paddingLeft, c.borderTopWidth, c.getPropertyValue('margin-left'), getComputedStyle(document.getElementById('gone')).display].join()") == "block,200px,5px,1px,20px,none"
  @test js(l, "matchMedia('(max-width: 500px)').matches && !matchMedia('(min-width: 500px)').matches") == true
  # A page that's narrower now
  resize!(l, 200)
  @test js(l, "innerWidth + ' ' + document.getElementById('p').getBoundingClientRect().width") == "200 200"
  @test Live.page!(l).wide == 200
  close(l)
end

@testset "a script watches the page" begin
  l = running("<body><div id=d><p>a</p></div></body>")
  js(l, """var seen = [], d = document.getElementById('d')
    var o = new MutationObserver(records => { for (const r of records) seen.push(r.type + ' ' + (r.attributeName || '') + r.addedNodes.length + r.removedNodes.length + ' ' + r.oldValue) })
    o.observe(d, {childList: true, attributes: true, attributeOldValue: true, characterData: true, subtree: true})
    d.setAttribute('title', 'one'); d.setAttribute('title', 'two'); d.appendChild(document.createElement('i')); d.firstChild.remove(); d.lastChild.textContent = 'x'""")
  @test js(l, "seen.join('|')") == "attributes title00 null|attributes title00 one|childList 10 null|childList 01 null|childList 10 null"
  js(l, "o.disconnect(); d.setAttribute('title', 'three')")
  @test js(l, "seen.length") == 5
  close(l)
end

@testset "elements that a page defines" begin
  l = running("<body><x-count id=a start=2>old</x-count><p id=p>para</p></body>")
  js(l, """var heard = []
    class Count extends HTMLElement {
      static observedAttributes = ['start']
      constructor() { super(); heard.push('made ' + this.id) }
      connectedCallback() { heard.push('in ' + this.id); this.textContent = 'count ' + this.getAttribute('start') }
      disconnectedCallback() { heard.push('out ' + this.id) }
      attributeChangedCallback(name, old, value) { heard.push(name + ' ' + old + '>' + value) }
      bump() { return 'bumped' }
    }
    var waited = ''; customElements.whenDefined('x-count').then(C => { waited = C.name })
    customElements.define('x-count', Count)""")
  # The element in the page becomes one of the class: it's made, told of its attributes, and told that it's in the page
  @test js(l, "heard.join('|')") == "made a|start null>2|in a"
  @test js(l, "(document.getElementById('a') instanceof Count) + document.getElementById('a').bump()") == "truebumped"
  @test js(l, "waited + (customElements.get('x-count') === Count) + customElements.getName(Count)") == "Counttruex-count"
  @test occursin("count 2", join(w.before * String(w.letters) for w in Live.page!(l).words))
  # Only an attribute that it watches is told of
  @test js(l, "heard = []; document.getElementById('a').setAttribute('start', '5'); document.getElementById('a').setAttribute('other', '1'); heard.join('|')") == "start 2>5"
  # One made by createElement, by `new` and by innerHTML, one taken out, and one moved
  @test js(l, """heard = []; var b = document.createElement('x-count'); b.id = 'b'; document.body.appendChild(b)
    var c = new Count(); c.id = 'c'; document.body.appendChild(c)
    document.getElementById('p').innerHTML = '<x-count id=d start=1></x-count>'
    b.remove(); document.body.appendChild(document.getElementById('a')); heard.join('|')""") == "made |in b|made |in c|made d|start null>1|in d|out b|out a|in a"
  @test js(l, "try { customElements.define('bad', class extends HTMLElement {}) } catch (e) { e.name }") == "SyntaxError"
  @test js(l, "try { new (class extends HTMLElement {})() } catch (e) { e.name + ': ' + e.message }") == "TypeError: Illegal constructor"
  # A shadow tree holds what a script puts in it, encapsulates queries, and renders in place of unslotted light DOM
  @test js(l, "var s = document.body.attachShadow({mode: 'open'}); s.innerHTML = '<i>shadowed</i>'; '' + (s.host === document.body) + (document.body.shadowRoot === s) + s.querySelector('i').textContent + document.querySelectorAll('i').length") == "truetrueshadowed0"
  @test occursin("shadowed", join(w.before * String(w.letters) for w in Live.page!(l).words))
  @test !occursin("count 1", join(w.before * String(w.letters) for w in Live.page!(l).words))
  close(l)
end

@testset "sheets that a script makes" begin
  l = running("<body><p id=p>para <b id=b>bold</b></p></body>")
  colour(id) = js(l, "getComputedStyle(document.getElementById('$id')).color")
  js(l, "var sheet = new CSSStyleSheet(); sheet.replaceSync('p { color: rgb(255, 0, 0) } /* a note */ @media (width > 1px) { b { color: rgb(0, 0, 255) } } @import url(x.css);'); document.adoptedStyleSheets = [sheet]")
  @test js(l, "sheet.cssRules.length + ' ' + sheet.cssRules[0].selectorText") == "2 p" && colour("p") == "rgb(255, 0, 0)" && colour("b") == "rgb(0, 0, 255)"
  # A sheet that's added to the list, and a rule that's taken out
  js(l, "var two = new CSSStyleSheet(); two.replaceSync('p { color: rgb(0, 128, 0) }'); document.adoptedStyleSheets.push(two)")
  @test colour("p") == "rgb(0, 128, 0)"
  js(l, "sheet.insertRule('i { color: green }', 1); sheet.deleteRule(0); two.replaceSync('')")
  @test js(l, "sheet.cssRules.map(r => r.cssText).join(' ; ')") == "i { color: green } ; @media (width > 1px) { b { color: rgb(0, 0, 255) } }" && colour("p") == "rgb(0, 0, 0)"
  @test js(l, "try { sheet.insertRule('not a rule') } catch (e) { e.name }") == "SyntaxError"
  close(l)
end

@testset "nodes that no script holds" begin
  l = running("<body><div id=keep></div></body>")
  s = l.scripts
  js(l, "var keep = document.getElementById('keep'); keep.mine = 'still here'; var held = document.createElement('b')")
  js(l, "for (let i = 0; i < 500; i++) { const e = document.createElement('i'); document.body.appendChild(e); e.remove() }")
  @test length(s.nodes) > 500
  # JavaScriptCore frees what no script can reach when it chooses. This asks it to do so now, which its public headers don't offer.
  now = Base.Libc.Libdl.dlsym(Base.Libc.Libdl.dlopen(JS.LIB), :JSSynchronousGarbageCollectForDebugging; throw_error=false)
  if now !== nothing
    ccall(now, Cvoid, (Ptr{Cvoid},), s.js.ref)
    Script.sweep!(s)
    @test length(s.nodes) < 50
    # What a script still holds, and what's in the page, is kept, with what the script put on it
    @test js(l, "held.tagName + keep.mine + document.getElementById('keep').mine + (document.getElementById('keep') === keep)") == "Bstill herestill heretrue"
    js(l, "keep = null")
    ccall(now, Cvoid, (Ptr{Cvoid},), s.js.ref)
    Script.sweep!(s)
    @test js(l, "document.getElementById('keep').mine") == "still here"
  end
  close(l)
end

@testset "what else a browser has" begin
  l = running("<body><form id=f><input name=q value=hi><select id=sel><option value=a>A<option value=b selected>B</select><textarea id=ta>text</textarea></form><template id=t><p>in a template</p></template></body>")
  @test js(l, "atob(btoa('héllo'.normalize('NFC').replace('é', 'e'))) + btoa('ab')") == "helloYWI="
  # Text as UTF-8 bytes and back. A byte that can't be read is U+FFFD, and a letter cut in two waits for its other bytes.
  @test js(l, "var bytes = new TextEncoder().encode('héllo 😀'); bytes.length + ' ' + new TextDecoder().decode(bytes) + ' ' + new TextDecoder().decode(new Uint8Array([0xff, 0x61]))") == "11 héllo 😀 �a"
  @test js(l, "var d = new TextDecoder(); d.decode(new Uint8Array([0xe2, 0x82]), {stream: true}) + d.decode(new Uint8Array([0xac])) + new TextDecoder('windows-1252').decode(new Uint8Array([0x80, 0x41])) + new TextDecoder().decode(new Uint8Array([0xef, 0xbb, 0xbf, 0x42]))") == "€€AB"
  @test js(l, "JSON.stringify(new TextEncoder().encodeInto('aé€', new Uint8Array(3))) + Array.from(new TextEncoder().encode('\\ud800x')).join(',')") == "{\"read\":2,\"written\":3}239,191,189,120"
  @test js(l, "new Request('https://a.org/x', {method: 'post'}).method + ' ' + new Request(new Request('https://a.org/y')).url") == "POST https://a.org/y"
  @test js(l, "localStorage.setItem('k', 5); localStorage.getItem('k') + localStorage.length + sessionStorage.getItem('k')") == "51null"
  @test js(l, "var u = new Uint8Array(8); crypto.getRandomValues(u); crypto.randomUUID().length + (u.some(x => x > 0) ? ' filled' : '')") == "36 filled"
  @test js(l, "var q = document.querySelector('input'); q.value + q.form.id + q.type + document.getElementById('sel').value + document.getElementById('sel').selectedIndex + document.getElementById('ta').value") == "hiftextb1text"
  @test js(l, "q.value = 'changed'; document.getElementById('sel').value = 'a'; document.forms[0].elements.length") == 3
  @test js(l, "q.getAttribute('value') + document.getElementById('sel').selectedOptions[0].text") == "changedA"
  @test js(l, "var t = document.getElementById('t'); var c = t.content.cloneNode(true); document.body.appendChild(c); document.body.lastChild.textContent + t.content.childNodes.length + t.content.isConnected") == "in a template1false"
  @test js(l, "var w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT), n = 0; while (w.nextNode()) n++; n") == 4
  # What's in a <template> is no part of the page
  @test js(l, "document.querySelectorAll('p').length + ' ' + t.childNodes.length + ' ' + t.innerHTML + ' ' + t.content.firstChild.tagName + ' ' + t.cloneNode(true).content.textContent") == "1 0 <p>in a template</p> P in a template"
  @test js(l, "var d = document.createElement('div'); d.innerHTML = '<template><b>x</b></template>'; d.firstChild.content.childNodes.length + d.innerHTML + d.querySelectorAll('b').length") == "1<template><b>x</b></template>0"
  @test js(l, "var spare = document.implementation.createHTMLDocument('t'); spare.body.innerHTML = '<form></form><form></form>'; spare.body.childNodes.length + spare.title + (spare.body.ownerDocument === document)") == "2ttrue"
  @test js(l, "new URLSearchParams('a=1&b=two%20words').get('b') + new URLSearchParams({x: 1}).toString() + CSS.escape('a.b')") == "two wordsx=1a\\.b"
  @test js(l, "typeof XMLHttpRequest + typeof AbortController + typeof IntersectionObserver + navigator.userAgent.includes('AppleWebKit') + (window === self && window === globalThis)") == "functionfunctionfunctiontruetrue"
  @test js(l, "document.createRange().createContextualFragment('<i>x</i><b>y</b>').childNodes.length") == 2
  @test js(l, "var img = new Image(); img.src = 'a.png'; img.tagName + img.getAttribute('src')") == "IMGa.png"
  # A frame's address is its tag's `src`, and a frame has no window of its own here
  @test js(l, "var f = document.createElement('iframe'); f.src = 'https://example.com/a'; f.width = 300; f.getAttribute('src') + ' ' + f.getAttribute('width') + ' ' + f.contentWindow") == "https://example.com/a 300 null"
  # CSS.supports works for both two-argument and single-argument forms
  @test js(l, "[CSS.supports('display', 'grid'), CSS.supports('display', 'bogus'), CSS.supports('-webkit-backdrop-filter', 'none'), CSS.supports('--x', '1'), CSS.supports('(display: flex)')].join()") == "true,false,true,true,true"
  # Setting innerHTML on a <script> keeps raw text without HTML-parsing `<` as a tag
  @test js(l, "var sc = document.createElement('script'); sc.innerHTML = 'for(var i=0;i<3;i++){}'; sc.textContent") == "for(var i=0;i<3;i++){}"
  close(l)
end

@testset "streams and message channel" begin
  l = running("<body></body>")
  js(l, raw"""
    globalThis.streamOut = '';
    const rs = new ReadableStream({
      start(c) { c.enqueue('he'); c.enqueue('llo'); c.close(); }
    });
    const ts = new TransformStream({
      transform(chunk, c) { c.enqueue(chunk.toUpperCase()); }
    });
    const reader = rs.pipeThrough(ts).getReader();
    (async () => {
      while (true) {
        const {value, done} = await reader.read();
        if (done) break;
        globalThis.streamOut += value;
      }
    })();

    globalThis.msgOut = [];
    const ch = new MessageChannel();
    ch.port1.onmessage = e => globalThis.msgOut.push('1:' + e.data);
    ch.port2.addEventListener('message', e => globalThis.msgOut.push('2:' + e.data));
    ch.port2.postMessage('ping');
    ch.port1.postMessage('pong');

    globalThis.respOut = '';
    new Response('abc').body.getReader().read().then(({value}) => {
      globalThis.respOut = new TextDecoder().decode(value);
    });
  """)
  Live.step!(l)
  @test js(l, "globalThis.streamOut") == "HELLO"
  @test js(l, "globalThis.msgOut.join(',')") == "1:ping,2:pong"
  @test js(l, "globalThis.respOut") == "abc"
  close(l)
end

@testset "pointer events, crossing, and CSS pseudo-states" begin
  l = running("""
    <style>
      body { margin: 0 }
      #outer { width: 200px; height: 200px; background: rgb(10, 10, 10); }
      #btn { width: 100px; height: 50px; background: rgb(20, 20, 20); color: rgb(0, 0, 0); transform: translateX(10px); box-sizing: border-box; z-index: 5; border-radius: 8px; }
      #btn:hover { color: rgb(200, 0, 0); }
      #btn:active { background: rgb(0, 200, 0); }
      #btn:focus { outline: 1px solid blue; color: rgb(0, 0, 200); }
      #outer:focus-within { background: rgb(50, 50, 50); }
    </style>
    <body><div id=outer><button id=btn>Go</button></div></body>
  """)
  js(l, raw"""
    globalThis.evLog = [];
    const outer = document.getElementById('outer');
    const btn = document.getElementById('btn');
    for (const [name, el] of [['outer', outer], ['btn', btn]]) {
      for (const t of ['pointerenter', 'mouseenter', 'pointerleave', 'mouseleave', 'pointerdown', 'pointerup']) {
        el.addEventListener(t, e => globalThis.evLog.push(name + ':' + t + ':' + (e instanceof PointerEvent)));
      }
    }
  """)
  Live.page!(l)
  # Hover over #btn at (20, 20)
  Live.move!(l, 20.0, 20.0)
  @test js(l, "getComputedStyle(document.getElementById('btn')).color") == "rgb(200, 0, 0)"
  @test js(l, "getComputedStyle(document.getElementById('btn')).transform") == "matrix(1, 0, 0, 1, 10, 0)"
  @test js(l, "getComputedStyle(document.getElementById('btn')).boxSizing") == "border-box"
  @test js(l, "getComputedStyle(document.getElementById('btn')).zIndex") == "5"
  @test js(l, "getComputedStyle(document.getElementById('btn')).borderRadius") == "8px"
  # Entering #btn fires outer enter before btn enter
  @test js(l, "globalThis.evLog.join(',')") == "outer:pointerenter:true,outer:mouseenter:false,btn:pointerenter:true,btn:mouseenter:false"
  # Press activates :active and fires pointerdown
  Live.press!(l, 20.0, 20.0)
  @test js(l, "getComputedStyle(document.getElementById('btn')).backgroundColor") == "rgb(0, 200, 0)"
  Live.release!(l, 20.0, 20.0)
  @test js(l, "getComputedStyle(document.getElementById('btn')).backgroundColor") == "rgb(20, 20, 20)"
  # Focus sets :focus on #btn and :focus-within on #outer
  js(l, "document.getElementById('btn').focus()")
  @test js(l, "getComputedStyle(document.getElementById('btn')).color") == "rgb(0, 0, 200)"
  @test js(l, "getComputedStyle(document.getElementById('outer')).backgroundColor") == "rgb(50, 50, 50)"
  # Moving out of #btn into #outer fires leave only on #btn
  js(l, "globalThis.evLog.length = 0")
  Live.move!(l, 150.0, 150.0)
  @test js(l, "globalThis.evLog.join(',')") == "btn:pointerleave:true,btn:mouseleave:false"
  close(l)
end

@testset "WAAPI animations and live observers" begin
  l = running("""
    <style>
      body { margin: 0 }
      #box { width: 100px; height: 50px; }
      #below { margin-top: 1200px; width: 100px; height: 50px; }
    </style>
    <body><div id=box></div><div id=below></div></body>
  """; high=400)
  js(l, raw"""
    globalThis.box = document.getElementById('box');
    globalThis.below = document.getElementById('below');
    // Framer Motion linear() easing feature test
    globalThis.linOk = !!document.createElement('div').animate({opacity: 0}, {easing: 'linear(0, 1)'});
    globalThis.animDone = false;
    globalThis.anim = box.animate({opacity: [0, 1], transform: ['translateX(0px)', 'translateX(100px)']}, {duration: 200, fill: 'forwards', easing: 'linear'});
    anim.onfinish = () => { globalThis.animDone = true; };

    globalThis.resizes = [];
    const ro = new ResizeObserver(entries => {
      for (const e of entries) globalThis.resizes.push(Math.round(e.contentRect.width) + 'x' + Math.round(e.contentRect.height));
    });
    ro.observe(box);

    globalThis.intersections = [];
    const io = new IntersectionObserver(entries => {
      for (const e of entries) globalThis.intersections.push(e.target.id + ':' + e.isIntersecting);
    });
    io.observe(box);
    io.observe(below);
  """)
  @test js(l, "globalThis.linOk") == true
  @test js(l, "document.getAnimations().length") == 1
  @test js(l, "document.documentElement.getAnimations({subtree: true}).length") == 1
  # Step halfway through animation (100ms)
  l.scripts.started -= 0.1
  Live.step!(l)
  op = parse(Float64, js(l, "box.style.opacity"))
  @test 0.4 <= op <= 0.65
  @test js(l, "globalThis.resizes.join(',')") == "100x50"
  @test js(l, "globalThis.intersections.join(',')") == "box:true,below:false"
  # Finish animation (250ms total)
  l.scripts.started -= 0.2
  Live.step!(l)
  @test js(l, "globalThis.animDone") == true
  @test js(l, "box.style.opacity") == "1"
  @test js(l, "box.style.transform") == "translateX(100px)"
  # Resize box -> ResizeObserver fires again!
  js(l, "box.style.width = '240px'")
  Live.step!(l)
  @test js(l, "globalThis.resizes.join(',')") == "100x50,240x50"
  # Scroll down to #below -> IntersectionObserver fires!
  Live.scroll!(l, 1100.0)
  Live.step!(l)
  @test occursin("below:true", js(l, "globalThis.intersections.join(',')"))
  close(l)
end

@testset "compositor fast path and extra web APIs" begin
  l = running("""
    <style>
      body { margin: 0 }
      #card { width: 100px; height: 50px; background: rgb(100, 100, 100); opacity: 0.5; transform: translateX(10px); }
      #gone { display: none; }
    </style>
    <body><div id=card></div><div id=gone></div></body>
  """; wide=800, high=600)
  p1 = Live.page!(l)
  # Mutate only opacity and transform -> compositor fast path reuses `p1`!
  js(l, "const c = document.getElementById('card'); c.style.opacity = '0.8'; c.style.transform = 'translateX(40px)';")
  p2 = Live.page!(l)
  @test p2 === p1
  @test js(l, "getComputedStyle(document.getElementById('card')).opacity") == "0.8"
  @test js(l, "getComputedStyle(document.getElementById('card')).transform") == "matrix(1, 0, 0, 1, 40, 0)"
  # Reading getBoundingClientRect after composited transform flushes exact transformed position!
  @test js(l, "Math.round(document.getElementById('card').getBoundingClientRect().left)") == 40
  # Mutating a layout property triggers a full relayout
  p3 = Live.page!(l)
  js(l, "document.getElementById('card').style.width = '180px'")
  p4 = Live.page!(l)
  @test p4 !== p3
  @test js(l, "Math.round(document.getElementById('card').getBoundingClientRect().width)") == 180
  # Extra Web APIs: ShadowRoot, DOMRect, checkVisibility, clipboard, visualViewport
  @test js(l, "var host = document.createElement('div'); var sr = host.attachShadow({mode: 'open'}); (sr instanceof ShadowRoot) && (sr instanceof DocumentFragment)") == true
  @test js(l, "var r = document.getElementById('card').getBoundingClientRect(); (r instanceof DOMRect) && (new DOMRect(1, 2, 3, 4).right === 4)") == true
  @test js(l, "document.getElementById('card').checkVisibility() && !document.getElementById('gone').checkVisibility()") == true
  @test js(l, "visualViewport.width === 800 && visualViewport.height === 600 && visualViewport.scale === 1") == true
  js(l, "globalThis.clip = ''; navigator.clipboard.writeText('hi').then(() => navigator.clipboard.readText()).then(t => { globalThis.clip = t })")
  Live.step!(l)
  @test js(l, "globalThis.clip") == "hi"
  close(l)
end

@testset "SPA routing, fetch headers, link load, and live attributes" begin
  seen_headers = Vector{String}[]
  loader = (addr::AbstractString, headers::Union{Nothing,Vector{String}}=nothing) -> begin
    if headers !== nothing
      push!(seen_headers, copy(headers))
      if any(h -> startswith(lowercase(h), "rsc:"), headers)
        return (text="0:{\"ok\":true}\n", type="text/x-component", url=String(addr), status=200)
      end
      return (text="<html>plain</html>", type="text/html", url=String(addr), status=200)
    end
    endswith(addr, ".css") ? Vector{UInt8}("body { color: red }") : nothing
  end
  l = Live.live("<!DOCTYPE html><head></head><body><div id=d a=1 b=2></div></body>"; wide=800, high=600, base="https://example.com/", load=loader)
  Live.page!(l)
  # 1. fetch forwards custom headers and returns content-type header on Response
  js(l, """
    globalThis.rscCt = '';
    globalThis.rscBody = '';
    fetch('/page?_rsc=1', {headers: {rsc: '1', 'next-url': '/'}}).then(r => {
      globalThis.rscCt = r.headers.get('content-type');
      return r.text();
    }).then(t => { globalThis.rscBody = t; });
  """)
  Live.step!(l)
  @test js(l, "globalThis.rscCt") == "text/x-component"
  @test js(l, "globalThis.rscBody") == "0:{\"ok\":true}\n"
  @test !isempty(seen_headers) && any(h -> lowercase(h) == "rsc: 1", seen_headers[1])
  # 2. history.pushState / replaceState update location.href and URL setters normalize leading delimiters
  js(l, "history.pushState({p: 1}, '', '/components/button');")
  @test js(l, "location.href") == "https://example.com/components/button"
  @test js(l, "location.pathname") == "/components/button"
  js(l, "history.replaceState({p: 2}, '', '/components/card?tab=code#api');")
  @test js(l, "location.pathname") == "/components/card" && js(l, "location.search") == "?tab=code" && js(l, "location.hash") == "#api"
  @test js(l, "var u = new URL('https://example.com'); u.pathname = 'v1/client'; u.search = 'a=1'; u.hash = 'top'; u.href") == "https://example.com/v1/client?a=1#top"
  # 3. Dynamic <link rel="preload" as="style"> and <link rel="stylesheet"> fire load and populate .sheet
  js(l, """
    globalThis.linkLoads = [];
    const l1 = document.createElement('link');
    l1.rel = 'preload'; l1.as = 'style'; l1.href = '/a.css';
    l1.addEventListener('load', () => globalThis.linkLoads.push('preload'));
    document.head.appendChild(l1);
    const l2 = document.createElement('link');
    l2.rel = 'stylesheet'; l2.href = '/b.css';
    l2.addEventListener('load', () => globalThis.linkLoads.push('sheet:' + !!l2.sheet));
    document.head.appendChild(l2);
  """)
  Live.step!(l)
  @test js(l, "globalThis.linkLoads.join(',')") == "preload,sheet:true"
  # 4. Live attributes NamedNodeMap + removeAttributeNode (React 19 clearNode loop)
  @test js(l, """
    const d = document.getElementById('d');
    const attrs = d.attributes;
    let removed = 0;
    while (attrs.length > 0 && removed < 10) { d.removeAttributeNode(attrs[0]); removed++; }
    removed + ':' + d.attributes.length;
  """) == "3:0"
  # 5. PopStateEvent and standard event constructors
  @test js(l, "new PopStateEvent('popstate', {state: {x: 1}}).state.x === 1 && new HashChangeEvent('hashchange', {newURL: 'a'}).newURL === 'a'") == true
  close(l)
end

@testset "incremental style caching and invalidation" begin
  html = """<!DOCTYPE html><html><head><style>
    * { margin: 0; padding: 0; }
    .group { width: 100px; height: 40px; }
    .group:hover .gchild { color: rgb(255, 0, 0); }
    .peer:hover ~ .psib { color: rgb(0, 128, 0); }
    .a { color: rgb(1, 2, 3); }
    .a.on + .b { color: rgb(4, 5, 6); }
    .wrap:has(.flag.yes) .target { color: rgb(7, 8, 9); }
    .list > span:last-child { color: rgb(10, 20, 30); }
    .untouched { color: rgb(50, 60, 70); }
  </style></head><body>
    <div id=demos>
      <div id=g class=group><span id=gc class=gchild>Hover me</span></div>
      <div><div id=p class=peer style="width:100px;height:40px">Peer</div><div id=ps class=psib>Sib</div></div>
      <div id=a class=a>A</div><div id=b class=b>B</div>
      <div id=w class=wrap><span id=f class=flag>F</span><span id=t class=target>T</span></div>
      <div id=ls class=list><span id=s1>1</span><span id=s2>2</span></div>
    </div>
    <div id=u class=untouched><span id=uc>Static</span></div>
  </body></html>"""
  l = Live.live(html; wide=400, high=400)
  Live.page!(l)
  @test js(l, "getComputedStyle(document.getElementById('gc')).color") == "rgb(0, 0, 0)"
  @test js(l, "getComputedStyle(document.getElementById('ps')).color") == "rgb(0, 0, 0)"
  @test js(l, "getComputedStyle(document.getElementById('b')).color") == "rgb(0, 0, 0)"
  @test js(l, "getComputedStyle(document.getElementById('t')).color") == "rgb(0, 0, 0)"
  @test js(l, "getComputedStyle(document.getElementById('s2')).color") == "rgb(10, 20, 30)"
  @test js(l, "getComputedStyle(document.getElementById('uc')).color") == "rgb(50, 60, 70)"
  @test js(l, "document.getElementById('g').getBoundingClientRect().height") == 40
  # Capture Style identity of untouched element before mutations
  u_el = only(filter(c -> c isa Dom.Element && Dom.attr(c, "id") == "u", l.doc.body.children))
  Live.fill_boxes!(l)
  u_style_before = l.boxes[u_el].style
  # 1. Hover .group -> .gchild turns red, untouched element reuses exact Style pointer
  Live.move!(l, 10.0, 10.0)
  Live.page!(l)
  @test js(l, "getComputedStyle(document.getElementById('gc')).color") == "rgb(255, 0, 0)"
  Live.fill_boxes!(l)
  @test l.boxes[u_el].style === u_style_before
  # 2. Move hover to .peer -> .gchild resets, .psib turns green
  Live.move!(l, 10.0, 55.0)
  Live.page!(l)
  @test js(l, "getComputedStyle(document.getElementById('gc')).color") == "rgb(0, 0, 0)"
  @test js(l, "getComputedStyle(document.getElementById('ps')).color") == "rgb(0, 128, 0)"
  # 3. Attribute class change invalidates `+` sibling and `:has()` ancestor descendant
  js(l, "document.getElementById('a').classList.add('on'); document.getElementById('f').classList.add('yes');")
  Live.page!(l)
  @test js(l, "getComputedStyle(document.getElementById('b')).color") == "rgb(4, 5, 6)"
  @test js(l, "getComputedStyle(document.getElementById('t')).color") == "rgb(7, 8, 9)"
  Live.fill_boxes!(l)
  @test l.boxes[u_el].style === u_style_before
  # 4. Structural insertion invalidates :last-child on previous sibling
  js(l, "const s3 = document.createElement('span'); s3.id = 's3'; s3.textContent = '3'; document.getElementById('ls').appendChild(s3);")
  Live.page!(l)
  @test js(l, "getComputedStyle(document.getElementById('s2')).color") == "rgb(0, 0, 0)"
  @test js(l, "getComputedStyle(document.getElementById('s3')).color") == "rgb(10, 20, 30)"
  close(l)
end

@testset "@starting-style, calc() transition delay, and live prefers-reduced-motion" begin
  html = """<!DOCTYPE html><html><head><style>
    .menu { --menu-y: -10px; opacity: 1; transform: none; transition: opacity 4s linear, transform 6s linear; }
    .item { opacity: 1; transition: opacity 4s linear calc(min(var(--i, 0), 4) * 500ms); }
    @starting-style {
      .menu[data-state="open"] { opacity: 0; transform: translate(0px, var(--menu-y)) scale(0.9); }
      .menu[data-state="open"] .item { opacity: 0; }
    }
    @media (prefers-reduced-motion: reduce) {
      .menu, .item { transition: none; }
    }
  </style></head><body><div id=host></div></body></html>"""
  l = Live.live(html; wide=400, high=400)
  Live.page!(l)
  # Live pages report prefers-reduced-motion: no-preference (both explicit and boolean media feature)
  @test js(l, "window.matchMedia('(prefers-reduced-motion: reduce)').matches") == false
  @test js(l, "window.matchMedia('(prefers-reduced-motion)').matches") == false
  @test js(l, "window.matchMedia('(prefers-reduced-motion: no-preference)').matches") == true
  # Elements inside opacity: 0 (without transform) still report non-zero layout rects for getBoundingClientRect
  l_op = Live.live("""<!doctype html><style>body{margin:0} #wrap{opacity:0} #inner{display:inline-block;width:72px;height:20px;visibility:hidden} #btn{cursor:pointer}</style><div id="wrap"><span id="inner">Forward</span></div><button id="btn"><span id="lbl">Click</span></button>"""; wide=400, high=200)
  Live.page!(l_op)
  @test js(l_op, "document.getElementById('inner').getBoundingClientRect().width") ≈ 72.0 atol=0.5
  @test js(l_op, "getComputedStyle(document.getElementById('btn')).cursor") == "pointer"
  @test js(l_op, "getComputedStyle(document.getElementById('lbl')).cursor") == "pointer"
  close(l_op)
  # Mount an element with @starting-style and staggered calc() delay child
  js(l, """
    const m = document.createElement('div');
    m.id = 'm'; m.className = 'menu'; m.setAttribute('data-state', 'open');
    const it = document.createElement('div');
    it.id = 'it'; it.className = 'item'; it.style.setProperty('--i', '2');
    m.appendChild(it);
    document.getElementById('host').appendChild(m);
  """)
  p0 = Live.page!(l)
  # Entry transitions started from @starting-style (opacity 0, transform translate/scale)
  m_el = only(filter(c -> c isa Dom.Element && Dom.attr(c, "id") == "m", only(filter(c -> c isa Dom.Element && Dom.attr(c, "id") == "host", l.doc.body.children)).children))
  it_el = only(filter(c -> c isa Dom.Element && Dom.attr(c, "id") == "it", m_el.children))
  sh_m = l.options.clock.shown[m_el]
  sh_it = l.options.clock.shown[it_el]
  @test length(sh_m.runs) == 2
  @test any(r -> r.field == :opacity && r.from == 0.0 && r.to == 1.0 && r.long ≈ 4.0, sh_m.runs)
  @test any(r -> r.field == :transform && r.long ≈ 6.0, sh_m.runs)
  @test length(sh_it.runs) == 1 && sh_it.runs[1].field == :opacity && sh_it.runs[1].delay ≈ 1.0
  # Reset start times to now so cold-JIT compile time doesn't skew the compositor check
  now0 = time() - l.scripts.started
  for who in (m_el, it_el)
    sh = l.options.clock.shown[who]
    l.options.clock.shown[who] = Live.StyleMod.Shown(sh.style, [Live.StyleMod.Run(r.field, r.from, r.to, now0, r.long, r.delay, r.ease, r.name) for r in sh.runs], sh.busy)
  end
  # Compositor fast path advances opacity/transform in-place without relayout
  sleep(0.05)
  p1 = Live.page!(l)
  @test p1 === p0
  @test 0.0 < p1.list.composited[m_el][2].opacity < 1.0
  close(l)
end

@testset "Window, web globals, data: modules, and ES module live bindings" begin
  files = Dict{String,String}(
    "https://example.com/live-src.js" => """
      let fn;
      export function setFn(f) { fn = f; }
      export { fn as liveFn };
    """,
    "https://example.com/live-use.js" => """
      import { setFn, liveFn } from './live-src.js';
      window.beforeSet = typeof liveFn;
      setFn(x => x * 3);
      window.afterSet = liveFn(7);
    """,
    "https://example.com/cyc-a.js" => """
      import { getB } from './cyc-b.js';
      export const A = 40;
      window.cycResult = getB();
    """,
    "https://example.com/cyc-b.js" => """
      import { A } from './cyc-a.js';
      export function getB() { return A + 2; }
    """,
  )
  html = """<!DOCTYPE html><html><head>
    <script type="module" src="https://example.com/live-use.js"></script>
    <script type="module" src="https://example.com/cyc-a.js"></script>
    <script type="module">
      import { v as plainV } from "data:text/javascript,export%20const%20v%20%3D%2011%3B";
      import { v as b64V } from "data:text/javascript;base64,ZXhwb3J0IGNvbnN0IHYgPSAzMTs=";
      window.dataSum = plainV + b64V;
    </script>
  </head><body></body></html>"""
  l = Live.live(html; base="https://example.com/", load=u -> get(files, u, nothing))
  for _ in 1:5; Live.step!(l); end
  # Window constructor & browser identity (used by Ember's isBrowser detection)
  @test js(l, "typeof Window === 'function'") == true
  @test js(l, "self.constructor === Window") == true
  @test js(l, "window instanceof Window && window instanceof EventTarget") == true
  @test js(l, "Object.prototype.toString.call(window)") == "[object Window]"
  # structuredClone, PerformanceObserver, Blob/File/FormData, DOMParser
  @test js(l, "(() => { const a = {n: 1, d: new Date(1000), m: new Map([['k', [2,3]]])}; a.self = a; const b = structuredClone(a); return b !== a && b.self === b && b.d.getTime() === 1000 && b.m.get('k')[1] === 3; })()") == true
  @test js(l, "(() => { const po = new PerformanceObserver(() => {}); po.observe({entryTypes: ['measure']}); const r = po.takeRecords(); po.disconnect(); return Array.isArray(r) && Array.isArray(PerformanceObserver.supportedEntryTypes); })()") == true
  @test js(l, "(() => { const fd = new FormData(); fd.append('a', '1'); fd.append('f', new File(['hi'], 'a.txt', {type: 'text/plain'})); return fd instanceof FormData && fd.get('a') === '1' && fd.get('f') instanceof Blob && fd.get('f').name === 'a.txt'; })()") == true
  @test js(l, "(() => { const d = new DOMParser().parseFromString('<div id=\"x\">hello</div>', 'text/html'); return d !== document && d.body !== document.body && d.getElementById('x').textContent === 'hello'; })()") == true
  # data: URL ES modules & live ES module bindings (mutable export + circular import)
  @test js(l, "window.beforeSet") == "undefined"
  @test js(l, "window.afterSet") == 21
  @test js(l, "window.cycResult") == 42
  @test js(l, "window.dataSum") == 42
  @test isempty(filter(e -> e[1] == :error, l.scripts.log))
  close(l)
end

@testset "button wrapping, @container incremental cache, compositor transform-origin, and offscreen keyframes" begin
  html = """<!DOCTYPE html><html><head><style>
    body { margin: 0; font: 14px/18px Helvetica; }
    .frame { container-type: inline-size; width: 400px; }
    @container (min-width: 300px) {
      .card { width: 90px; padding: 6px; text-align: left; }
    }
    .ring { width: 40px; height: 20px; }
    @keyframes shimmer { 0% { background-position: 100% 0; } 100% { background-position: 0 0; } }
    .far { margin-top: 2500px; height: 20px; background: linear-gradient(90deg, #eee, #fff); animation: shimmer 2s linear infinite; }
  </style></head><body>
    <div class="frame">
      <button id="plan" class="card"><span id="blurb" style="display:block">Core docs and boards</span></button>
      <div id="ring" class="ring" style="transform: none; transform-origin: 50% 50% 0; opacity: 1;"></div>
    </div>
    <div id="far" class="far">Offscreen shimmer</div>
  </body></html>"""
  l = Live.live(html; wide=600, high=400)
  p0 = Live.page!(l)
  # Button does not inherit UA white-space: pre, so long text inside wraps to multiple lines
  @test js(l, "getComputedStyle(document.getElementById('plan')).whiteSpace") == "normal"
  @test js(l, "document.getElementById('blurb').getBoundingClientRect().height") > 24.0
  # Incremental style memo is active even with @container rules on the page
  @test haskey(Live.StyleMod.STYLE_MEMO, l.options.clock)
  @test Live.StyleMod.last_containers(l.options.clock) !== nothing
  # Offscreen infinite keyframe animation does not report active visible motion at scroll=0
  @test Live.all_animations_offscreen(l) == true
  @test Live.active_motion(l) == false
  # Updating transform + transform-origin + opacity: 1 hits compositor fast path without relayout
  js(l, "const r = document.getElementById('ring'); r.style.transform = 'translate3d(25px, 0px, 0px)'; r.style.transformOrigin = '50% 50% 0'; r.style.opacity = '1';")
  p1 = Live.page!(l)
  @test p1 === p0
  @test js(l, "Math.round(document.getElementById('ring').getBoundingClientRect().left)") == 25
  # Microtask DOM mutations scheduled inside rAF are flushed before the very same frame's page!
  js(l, "requestAnimationFrame(() => { Promise.resolve().then(() => { document.getElementById('ring').style.transform = 'translate3d(60px, 0px, 0px)'; }); });")
  sleep(0.02)
  Live.step!(l)
  p2 = Live.page!(l)
  @test p2 === p0
  @test occursin("60px", Dom.attr(only(filter(c -> c isa Dom.Element && Dom.attr(c, "id") == "ring", only(filter(c -> c isa Dom.Element && Dom.attr(c, "class") == "frame", l.doc.body.children)).children)), "style"))
  @test js(l, "Math.round(document.getElementById('ring').getBoundingClientRect().left)") == 60
  # SVG descendant presentation attribute animations (e.g. stroke-dashoffset/pathLength) composite in-place without relayout
  l_svg = Live.live("""<!DOCTYPE html><svg width="20" height="20" viewBox="0 0 20 20"><path id="chk" d="M2 10 L8 16 L18 4" fill="none" stroke="black" stroke-dasharray="1 1" stroke-dashoffset="1" pathLength="1"/></svg>"""; wide=200, high=200)
  ps0 = Live.page!(l_svg)
  js(l_svg, "const p = document.getElementById('chk'); p.setAttribute('stroke-dashoffset', '0.25'); p.setAttribute('stroke', 'green');")
  ps1 = Live.page!(l_svg)
  @test ps1 === ps0
  svg_look = Live.Paint.SVG_LOOK[ps1.list]
  chk_el = only(filter(c -> c isa Dom.Element && Dom.attr(c, "id") == "chk", only(filter(c -> c isa Dom.Element && c.tag == "svg", l_svg.doc.body.children)).children))
  @test svg_look[chk_el].vars["stroke-dashoffset"] == "0.25"
  @test svg_look[chk_el].vars["stroke"] == "green"
  close(l_svg)
  close(l)
end

@testset "WAAPI KeyframeEffect, HTMLStyleElement.sheet, and SVGSVGElement" begin
  l = Live.live("""<!DOCTYPE html><html><head></head><body><div id="box">hi</div></body></html>"""; wide=400, high=300)
  # Standard KeyframeEffect + Animation constructor (used by Wix Motion, etc.)
  @test js(l, "typeof KeyframeEffect === 'function' && typeof Animation === 'function' && typeof CSSAnimation === 'function' && document.timeline instanceof DocumentTimeline") == true
  @test js(l, """
    (() => {
      const box = document.getElementById('box');
      const eff = new KeyframeEffect(box, [], {duration: 20, fill: 'forwards'});
      eff.updateTiming({duration: 10});
      eff.setKeyframes([{opacity: '0'}, {opacity: '0.5'}]);
      const anim = new Animation(eff, document.timeline);
      window._done = false;
      anim.addEventListener('finish', () => { window._done = true; });
      anim.play();
      return anim.playState + ':' + eff.getKeyframes().length + ':' + eff.getTiming().duration;
    })()
  """) == "running:2:10"
  sleep(0.03)
  Live.step!(l)
  @test js(l, "window._done") == true
  @test js(l, "document.getElementById('box').style.opacity") == "0.5"

  # HTMLStyleElement.sheet + insertRule/deleteRule + document.styleSheets (used by styled-components)
  @test js(l, """
    (() => {
      const st = document.createElement('style');
      if (st.sheet !== null) return 'detached-should-be-null';
      document.head.appendChild(st);
      if (!st.sheet || st.sheet.ownerNode !== st) return 'missing-sheet';
      st.sheet.insertRule('#box { color: rgb(255, 0, 0); }', 0);
      const found = document.styleSheets.some(s => s.ownerNode === st);
      return found + ':' + st.sheet.cssRules.length + ':' + st.textContent.includes('rgb(255, 0, 0)');
    })()
  """) == "true:1:true"
  # Detached createHTMLDocument().body style.sheet works too
  @test js(l, """
    (() => {
      const s = document.createElement('style');
      document.implementation.createHTMLDocument().body.insertBefore(s, null);
      s.innerHTML = '.a { display: block; }';
      return !!(s.sheet && s.sheet.cssRules.length === 1);
    })()
  """) == true

  # SVGSVGElement & SVG subclass hierarchy
  @test js(l, """
    (() => {
      const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
      const path = document.createElementNS('http://www.w3.org/2000/svg', 'path');
      return (svg instanceof SVGSVGElement) && (svg instanceof SVGGraphicsElement) && (svg instanceof SVGElement) &&
             (path instanceof SVGPathElement) && (path instanceof SVGGraphicsElement);
    })()
  """) == true
  close(l)
end

@testset "Shadow DOM rendering, live iframes + postMessage, async Image onload, POST fetch/XHR" begin
  # Shadow DOM renders with scoped styles, <slot> projection, and does not leak IDs into document.getElementById
  l_sh = Live.live("""<!DOCTYPE html><html><head><style>.card { height: 10px; }</style></head><body style="margin:0">
    <div id="host"><span class="slotted">Projected</span></div>
    <script>
      const h = document.getElementById('host');
      const sr = h.attachShadow({mode: 'open'});
      sr.innerHTML = '<style>.card { height: 80px; background: rgb(0, 128, 0); }</style><div id="inner" class="card"><slot></slot></div>';
    </script>
  </body></html>"""; wide=400, high=300)
  p_sh = Live.page!(l_sh)
  @test js(l_sh, "document.getElementById('inner')") === nothing
  @test js(l_sh, "document.getElementById('host').shadowRoot.getElementById('inner') !== null") == true
  @test js(l_sh, "Math.round(document.getElementById('host').getBoundingClientRect().height)") == 80
  @test any(w -> occursin("Projected", String(w.letters)), p_sh.words)
  close(l_sh)

  # Live <iframe> renders child page clipped in Subframe + bidirectional postMessage + XMLSerializer
  child_html = """<!DOCTYPE html><html><body style="margin:0"><div id="msg" style="height:40px">waiting</div><script>
    window.addEventListener('message', e => {
      document.getElementById('msg').textContent = 'got:' + e.data.kind;
      window.parent.postMessage({ack: e.data.kind}, '*');
    });
    window.parent.postMessage({ready: true}, '*');
  </script></body></html>"""
  parent_html = """<!DOCTYPE html><html><body style="margin:0">
    <iframe id="f" src="https://embed.example.com/frame.html" style="width:200px;height:100px;border:0"></iframe>
    <script>
      window._got = [];
      window.addEventListener('message', e => {
        window._got.push({data: e.data, origin: e.origin, fromFrame: e.source === document.getElementById('f').contentWindow});
        if (e.data && e.data.ready) document.getElementById('f').contentWindow.postMessage({kind: 'ping'}, '*');
      });
    </script>
  </body></html>"""
  l_if = Live.live(parent_html; wide=400, high=300, base="https://site.example.com/",
                   load=src -> src == "https://embed.example.com/frame.html" ? Vector{UInt8}(codeunits(child_html)) : nothing)
  p_if = Live.page!(l_if)
  for _ in 1:6
    Live.step!(l_if)
    p_if = Live.page!(l_if)
  end
  @test any(i -> i isa Live.Paint.Subframe, p_if.list.items)
  @test js(l_if, "window._got.length >= 2 && window._got[0].fromFrame && window._got[0].origin === 'https://embed.example.com' && window._got[1].data.ack === 'ping'") == true
  @test js(l_if, "new XMLSerializer().serializeToString(document.createElementNS('http://www.w3.org/2000/svg', 'svg')).includes('<svg')") == true
  close(l_if)

  # Async HTMLImageElement waits on :waiting without premature error, then fires load once bytes arrive
  ready_img = Ref(false)
  png1x1 = UInt8[0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a,0x00,0x00,0x00,0x0d,0x49,0x48,0x44,0x52,0x00,0x00,0x00,0x01,0x00,0x00,0x00,0x01,0x08,0x06,0x00,0x00,0x00,0x1f,0x15,0xc4,0x89,0x00,0x00,0x00,0x0d,0x49,0x44,0x41,0x54,0x78,0x9c,0x63,0x60,0x60,0x60,0xf8,0x0f,0x00,0x01,0x04,0x01,0x00,0x18,0xdd,0x8d,0xb4,0x00,0x00,0x00,0x00,0x49,0x45,0x4e,0x44,0xae,0x42,0x60,0x82]
  seen_post = Ref{Any}(nothing)
  loader_fn = (src, hdrs=nothing, method="GET", body=nothing) -> begin
    if src == "https://site.example.com/slow.png"
      return ready_img[] ? png1x1 : :waiting
    elseif src == "https://api.example.com/rpc" && method == "POST"
      seen_post[] = (hdrs, body)
      return (text="{\"ok\":true}", type="application/json", url=src, status=200)
    end
    nothing
  end
  l_async = Live.live("""<!DOCTYPE html><body><script>
    window._events = [];
    const im = new Image();
    im.onload = () => window._events.push('load');
    im.onerror = () => window._events.push('error');
    im.src = 'https://site.example.com/slow.png';
    const x = new XMLHttpRequest();
    x.open('POST', 'https://api.example.com/rpc');
    x.setRequestHeader('Content-Type', 'application/json');
    x.onload = () => { window._rpc = x.responseText; };
    x.send('{"a":1}');
  </script></body>"""; wide=200, high=200, base="https://site.example.com/", load=loader_fn)
  Live.step!(l_async)
  @test js(l_async, "window._events.length") == 0
  ready_img[] = true
  Live.step!(l_async)
  Live.step!(l_async)
  @test js(l_async, "window._events.join(',')") == "load"
  @test js(l_async, "window._rpc") == "{\"ok\":true}"
  @test seen_post[] !== nothing && seen_post[][2] == "{\"a\":1}"
  close(l_async)

  # Comments preserved, HTML attribute order preserved, :host styling, cloneNode custom element upgrade, HTMLSlotElement, iframe.sandbox, FileList, performance.timing
  l_wc = Live.live("""<!DOCTYPE html><body><!--ssr-marker--><div id="ord" z-attr="1" a-attr="2" m-attr="3"></div><iframe id="sb" sandbox="allow-scripts allow-same-origin"></iframe></body>"""; wide=300, high=200)
  @test js(l_wc, "document.body.firstChild.nodeType === 8 && document.body.firstChild.data === 'ssr-marker'") == true
  @test js(l_wc, "document.getElementById('ord').getAttributeNames().join(',')") == "id,z-attr,a-attr,m-attr"
  @test js(l_wc, "document.getElementById('sb').sandbox.contains('allow-scripts') && document.getElementById('sb').sandbox.toString().includes('allow-same-origin')") == true
  @test js(l_wc, "typeof FileList === 'function' && typeof HTMLSlotElement === 'function' && performance.timing.navigationStart > 0") == true
  js(l_wc, """
    class XBtn extends HTMLElement {
      static observedAttributes = ['variant'];
      constructor() { super(); this.variant = 'primary'; this.attachShadow({mode: 'open'}); }
      attributeChangedCallback(name, _old, val) { if (name === 'variant') this.variant = val; }
    }
    customElements.define('x-btn', XBtn);
    const tpl = document.createElement('template');
    tpl.innerHTML = '<!--part--><x-btn variant="plain"><span>Go</span></x-btn>';
    const frag = document.importNode(tpl.content, true);
    window._cloneComment = frag.firstChild.nodeType === 8 && frag.firstChild.data === 'part';
    const b = frag.querySelector('x-btn');
    document.body.appendChild(frag);
    const sh = new CSSStyleSheet();
    sh.replaceSync(':host([variant="plain"]) { background-color: rgb(10, 200, 30); }');
    b.shadowRoot.adoptedStyleSheets = [sh];
    b.shadowRoot.innerHTML = '<slot></slot>';
    window._b = b;
  """)
  @test js(l_wc, "window._cloneComment && window._b.variant === 'plain'") == true
  @test js(l_wc, "window._b.shadowRoot.childNodes.length === 1 && window._b.shadowRoot.firstChild instanceof HTMLSlotElement && window._b.shadowRoot.firstChild.assignedElements().length === 1") == true
  @test js(l_wc, "getComputedStyle(window._b).backgroundColor") == "rgb(10, 200, 30)"

  # React-style `inputValueTracking`: native user typing must bypass an instance `value` setter override so the framework sees the change
  l_trk = Live.live("""<!DOCTYPE html><body><input id="q" value=""><script>
    const q = document.getElementById('q');
    const desc = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
    let tracked = q.value;
    Object.defineProperty(q, 'value', {
      configurable: true,
      get() { return desc.get.call(this); },
      set(v) { tracked = String(v); desc.set.call(this, v); }
    });
    window._seen = [];
    q.addEventListener('input', () => {
      if (tracked !== q.value) {
        tracked = q.value;
        window._seen.push(q.value);
      }
    });
  </script></body>"""; wide=200, high=100)
  q_el = Ref{Any}(nothing)
  Live.walk(e -> Live.attr(e, "id") == "q" && (q_el[] = e), l_trk.doc.root)
  Live.input!(l_trk, q_el[], "radio")
  @test js(l_trk, "window._seen.join(',')") == "radio"
  close(l_trk)

  # offsetParent/offsetLeft/offsetTop relative to nearest positioned ancestor (excluding ancestor border)
  l_off = Live.live("""<!DOCTYPE html><body style="margin:0">
    <div id="rel" style="position:relative;margin:40px 0 0 60px;border:4px solid black;padding:10px">
      <div id="child" style="margin:5px 0 0 8px;width:50px;height:20px"></div>
    </div>
  </body>"""; wide=300, high=200)
  @test js(l_off, "var c = document.getElementById('child'); [c.offsetParent === document.getElementById('rel'), c.offsetLeft, c.offsetTop].join(',')") == "true,18,15"
  close(l_off)

  # WAAPI Animation Origin: external inline style writes during active animation or before cancel() in onfinish must not flicker/revert
  l_wa = Live.live("""<!DOCTYPE html><body><div id="t" style="opacity: 0; filter: blur(2px)">Hi</div><script>
    const t = document.getElementById('t');
    window._done = null;
    const anim = t.animate({ opacity: [0, 1] }, { duration: 250, fill: 'both' });
    anim.addEventListener('finish', () => {
      t.style.opacity = '1';
      anim.cancel();
      window._done = t.style.opacity;
    });
    window._anim = anim;
  </script></body>"""; wide=200, high=100)
  Live.page!(l_wa)
  sleep(0.06)
  Live.step!(l_wa)
  # Simulate React re-render writing stale inline opacity=0 mid-animation: live WAAPI value must win
  mid_val = js(l_wa, "(() => { const t = document.getElementById('t'); t.style.opacity = '0'; return Number(t.style.opacity); })()")
  @test mid_val > 0.1
  sleep(0.25)
  Live.step!(l_wa)
  @test js(l_wa, "window._done") == "1"
  @test js(l_wa, "document.getElementById('t').style.opacity") == "1"
  close(l_wa)

  # :focus-visible matches keyboard focus & text inputs, but NOT pointer clicks on buttons
  l_fv = Live.live("""<!DOCTYPE html><style>
    button:focus-visible { outline: 2px solid rgb(255, 0, 0); }
    input:focus-visible { outline: 2px solid rgb(0, 128, 0); }
  </style><body style="margin:0">
    <button id="b" style="width:100px;height:30px">Go</button>
    <input id="inp" type="text" style="width:100px;height:30px">
  </body>"""; wide=300, high=100)
  Live.page!(l_fv)
  Live.click!(l_fv, 40.0, 15.0)
  b_el = Ref{Any}(nothing)
  Live.walk(e -> Live.attr(e, "id") == "b" && (b_el[] = e), l_fv.doc.root)
  Live.focus!(l_fv, b_el[])
  p_click = Live.page!(l_fv)
  @test !any(it -> it isa Live.Paint.Edge && it.colors[1] == 0xffff0000, p_click.list.items)
  Live.key!(l_fv, "keydown", "Tab")
  p_key = Live.page!(l_fv)
  @test any(it -> it isa Live.Paint.Edge && it.colors[1] == 0xffff0000, p_key.list.items)
  Live.click!(l_fv, 150.0, 15.0)
  inp_el = Ref{Any}(nothing)
  Live.walk(e -> Live.attr(e, "id") == "inp" && (inp_el[] = e), l_fv.doc.root)
  Live.focus!(l_fv, inp_el[])
  p_inp = Live.page!(l_fv)
  @test any(it -> it isa Live.Paint.Edge && it.colors[1] == 0xff008000, p_inp.list.items)
  close(l_fv)

  # Pure CSS @keyframes transform & inline filter compositing advance in-place without replacing Paint.List
  l_cmp = Live.live("""<!DOCTYPE html><style>
    @keyframes spin { from { transform: rotate(0deg); } to { transform: rotate(360deg); } }
    #sp { width: 20px; height: 20px; animation: spin 1s linear infinite; }
  </style><body>
    <div id="sp"></div>
    <div id="fl" style="opacity: 1; filter: blur(0px); width: 40px; height: 20px;">Hi</div>
  </body>"""; wide=200, high=100)
  p1 = Live.page!(l_cmp)
  sp_el = Ref{Any}(nothing); fl_el = Ref{Any}(nothing)
  Live.walk(e -> Live.attr(e, "id") == "sp" && (sp_el[] = e), l_cmp.doc.root)
  Live.walk(e -> Live.attr(e, "id") == "fl" && (fl_el[] = e), l_cmp.doc.root)
  m1 = p1.list.composited[sp_el[]][1].m
  sleep(0.04)
  p2 = Live.page!(l_cmp)
  @test p2.list === p1.list
  @test p2.list.composited[sp_el[]][1].m != m1
  js(l_cmp, "document.getElementById('fl').style.filter = 'blur(4px)'")
  p3 = Live.page!(l_cmp)
  @test p3.list === p1.list
  lay_fl = p3.list.composited[fl_el[]][2]
  @test length(lay_fl.effects) == 1 && lay_fl.effects[1].kind == :blur && lay_fl.effects[1].x ≈ 4.0
  close(l_cmp)

  # Clean-subtree paint caching preserves stacking order (background behind foreground stacking-context child)
  l_po = Live.live("""<!DOCTYPE html><body style="margin:0">
    <div id="other" style="width:100px;height:20px">A</div>
    <div id="wrap">
      <div id="pill" style="position:relative;width:120px;height:32px;background:#fff;overflow:hidden">
        <div id="face" style="opacity:1"><button id="btn" style="width:120px;height:32px">Click me</button></div>
      </div>
    </div>
    <script>
      window._hits = 0;
      document.getElementById('btn').addEventListener('click', () => { window._hits++; });
    </script>
  </body>"""; wide=300, high=120)
  Live.page!(l_po)
  js(l_po, "document.getElementById('other').style.width = '140px'")
  Live.page!(l_po)
  js(l_po, "document.getElementById('other').style.width = '160px'")
  Live.page!(l_po)
  Live.click!(l_po, 60.0, 36.0)
  @test js(l_po, "window._hits") == 1
  close(l_po)

  # PageCache memory boundedness: replaced/removed Boxes and old Styles are GC-collectible (no unbounded memo retention),
  # and cached <svg> boxes only retain SVG subtree styles instead of the whole document's Look.
  let
    check_page_cache_gc() = begin
      l_mem = Live.live("""<!DOCTYPE html><body style="margin:0">
        <div id="keep"><svg width="16" height="16"><rect id="r" width="16" height="16" fill="red"/></svg></div>
        <div id="anim" style="width:100px;height:20px">tick</div>
        <div id="churn"></div>
      </body>"""; wide=300, high=200)
      Live.page!(l_mem)
      pc = Web.PAGE_CACHE[l_mem.options.clock]
      anim_el = only(filter(c -> c isa Dom.Element && Dom.attr(c, "id") == "anim", l_mem.doc.body.children))
      boxes = WeakRef[]     # the box that the element had in each frame
      note!() = (push!(boxes, WeakRef(pc.boxes[anim_el])); nothing)
      note!()
      # Churn styles and add/remove elements across frames
      for i in 1:40
        js(l_mem, "document.getElementById('anim').style.width = '$(100 + i)px'; document.getElementById('churn').innerHTML = '<div>item $i</div><div>extra $i</div>';")
        Live.page!(l_mem)
        note!()
      end
      Live.page!(l_mem)
      # No layout or paint cache keeps the boxes that were replaced. Julia itself can keep one or two for a
      # while, in a variable of a function that still runs, so this doesn't ask for all of them to be gone.
      GC.gc(true); GC.gc(true)
      @test count(r -> r.value !== nothing, boxes) <= 3
      # Removed DOM elements are pruned from pc.boxes (stays bounded, not 40*2 = 80+)
      @test length(pc.boxes) < 40
      # Cached SVG look contains SVG elements but does NOT retain unrelated HTML elements like #anim
      svg_look = Live.Paint.SVG_LOOK[l_mem.page.list]
      @test !haskey(svg_look, anim_el)
      close(l_mem)
    end
    check_page_cache_gc()
  end

  close(l_wc)
end

@testset "HTMLVideoElement, ProgressEvent, and binary fetch" begin
  # ProgressEvent constructor and fields
  l_ev = Live.live("""<!DOCTYPE html><body><script>
    const pe = new ProgressEvent('progress', {lengthComputable: true, loaded: 12, total: 48});
    window._pe = [pe instanceof Event, pe.type, pe.lengthComputable, pe.loaded, pe.total];
  </script></body>"""; wide=200, high=100)
  @test js(l_ev, "JSON.stringify(window._pe)") == "[true,\"progress\",true,12,48]"
  close(l_ev)

  # Binary fetch preserves raw bytes (including NUL and invalid UTF-8) through arrayBuffer() and ReadableStream
  raw_bin = UInt8[0x67, 0x6c, 0x54, 0x46, 0x02, 0x00, 0x00, 0x00, 0xff, 0x80, 0xfe, 0x01]
  bin_load(addr) = endswith(addr, "model.glb") ? raw_bin : nothing
  l_bin = Live.live("""<!DOCTYPE html><body><script>
    window._direct = null;
    window._stream = null;
    fetch('https://example.com/model.glb').then(r => r.arrayBuffer()).then(buf => {
      window._direct = Array.from(new Uint8Array(buf));
    });
    fetch('https://example.com/model.glb').then(r => new Response(r.body).arrayBuffer()).then(buf => {
      window._stream = Array.from(new Uint8Array(buf));
    });
  </script></body>"""; wide=200, high=100, load=bin_load, base="https://example.com/")
  for _ in 1:5
    Live.step!(l_bin)
  end
  @test js(l_bin, "JSON.stringify(window._direct)") == "[103,108,84,70,2,0,0,0,255,128,254,1]"
  @test js(l_bin, "JSON.stringify(window._stream)") == "[103,108,84,70,2,0,0,0,255,128,254,1]"
  close(l_bin)

  # HTMLVideoElement metadata, events, play/pause/seek backed by video.jl
  if Film.can_play() && isfile(joinpath(@__DIR__, "test_clip.mp4"))
    clip_bytes = read(joinpath(@__DIR__, "test_clip.mp4"))
    vid_load(addr) = endswith(addr, "clip.mp4") ? clip_bytes : nothing
    l_vid = Live.live("""<!DOCTYPE html><body>
      <video id="v" src="https://example.com/clip.mp4" muted playsinline></video>
      <script>
        const v = document.getElementById('v');
        window._events = [];
        for (const ev of ['loadedmetadata', 'canplay', 'play', 'playing', 'pause', 'seeked']) {
          v.addEventListener(ev, () => window._events.push(ev));
        }
        window._meta = [v.readyState >= v.HAVE_METADATA, v.readyState >= v.HAVE_FUTURE_DATA, Number.isFinite(v.duration) && v.duration > 0, v.videoWidth > 0, v.videoHeight > 0];
        v.currentTime = 0.25;
        v.play().then(() => { window._played = !v.paused; });
      </script>
    </body>"""; wide=300, high=200, load=vid_load, base="https://example.com/")
    for _ in 1:5
      Live.step!(l_vid)
    end
    @test js(l_vid, "JSON.stringify(window._meta)") == "[true,true,true,true,true]"
    @test js(l_vid, "window._played") == true
    @test js(l_vid, "window._events.includes('loadedmetadata') && window._events.includes('canplay') && window._events.includes('play') && window._events.includes('playing')") == true
    js(l_vid, "document.getElementById('v').pause()")
    Live.step!(l_vid)
    @test js(l_vid, "document.getElementById('v').paused") == true
    @test js(l_vid, "window._events.includes('pause')") == true
    close(l_vid)
  end
end

"The box of the element whose id is `id`, in the page that `l` showed last"
box_of(l, id) = begin
  walk(b) = begin
    b.element !== nothing && get(b.element.attrs, "id", "") == id && return b
    for k in Iterators.flatten((b.children, b.over))
      k.kind in (:text, :break) && continue
      found = walk(k)
      found === nothing || return found
    end
    nothing
  end
  walk(Live.seen(l).root)
end

@testset "a box with a place of its own stays put when the page is laid out again" begin
  # A heading hidden as text for screen readers is: `position: absolute` with no top, in a part that no script
  # changes. A layout after a script changed the line above reuses that part, and placed the heading again from
  # where the last layout had put it, a margin further each time. The page grew longer than what's in it.
  l = Live.live("""<!DOCTYPE html><style>body { margin: 0 } .vh { position: absolute; width: 1px; height: 1px; overflow: hidden }</style>
    <body><p id=n style="margin:0;height:20px">0</p><section><h2 id=h class=vh style="margin: 20px 7px">Hidden</h2><p style="margin:0;height:10px">Words</p></section>
    <footer style="height:30px">End</footer></body>"""; wide=400, high=100)
  tall = Live.page!(l).tall
  h = box_of(l, "h")
  x, y = h.x, h.y
  for i in 1:5
    js(l, "document.getElementById('n').textContent = '$i'")
    Live.page!(l)
  end
  h = box_of(l, "h")
  @test (h.x, h.y) == (x, y)
  @test Live.seen(l).tall == tall
  close(l)
end
