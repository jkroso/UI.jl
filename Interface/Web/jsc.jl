# Runs JavaScript with JavaScriptCore, the engine that macOS has for Safari.
# Nothing is added to the app: the engine is part of the system.
#
#     js = Context()                       # a world of JavaScript with its own globals
#     evaluate(js, "1 + 2")                # 3.0
#     js["double"] = x -> 2x               # a Julia function that a script can call
#     evaluate(js, "double(4)")            # 8.0
#     call(js, "double", 5)                # 10.0: call a global function by its name
#     js["answer"]                         # the value of a global
#     close(js)                            # give its memory back. A context that's dropped is closed after Julia frees it.
#
# How values cross:
#
#   Julia to JavaScript    nothing is null, missing is undefined, a number is a number, a string, a symbol or a
#                          character is a string, a vector or a tuple is an array, a dictionary or a named tuple is
#                          an object, a function is a function
#   JavaScript to Julia    null and undefined are nothing, a number is a Float64, an array is a Vector{Any}, and any
#                          other object is an `Object`: `o["name"]` reads a property of it and `o(args...)` calls it
#
# A function that a script calls very often, like one of WebGL's, can be
# `Raw(f)`: `f(c, args)` gets the script's values as they are, as JSValueRefs,
# and reads them with `number`, `flag`, `text` and `bytes`. That skips making a
# Julia value of each. `bytes` gives a typed array's memory itself, with no copy.
#
# A script that throws makes `evaluate` and `call` throw a `ScriptError`, which
# has the message, the line and the stack. A Julia function that throws while a
# script calls it throws an Error in the script, which the script can catch.
#
# A script that runs for longer than `limit` seconds is stopped, and that's a
# `ScriptError` too. Promises are settled before `evaluate` and `call` return.
#
# One thread at a time may use a context, and only from the main task of that
# thread. JavaScriptCore looks through the thread's stack for the values that a
# script still uses. A task that's made with @async or @spawn has a stack of its
# own, which JavaScriptCore knows nothing of: a script that ran there would end
# the program. So `Context`, `evaluate` and `call` throw an error there.

const LIB = Sys.isapple() ? "/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore" :
            Sys.iswindows() ? "JavaScriptCore.dll" : "libjavascriptcoregtk-4.1.so.0"
const AVAILABLE = Ref(false)
const Handle = Ptr{Cvoid}   # a JSValueRef, a JSObjectRef, a JSStringRef or a JSContextRef

"What a script threw"
struct ScriptError <: Exception
  message::String     # as the script would print it: "TypeError: x is not a function"
  file::String        # the name that its script was given
  line::Int           # 0 when it isn't known
  stack::String
end
Base.showerror(io::IO, e::ScriptError) = begin
  print(io, "ScriptError: ", e.message)
  e.line > 0 && print(io, " (", isempty(e.file) ? "line " : e.file * ":", e.line, ")")
  isempty(e.stack) || print(io, "\n", e.stack)
end

"A world of JavaScript"
mutable struct Context
  ref::Handle                     # the JSGlobalContextRef, or C_NULL once it's closed
  natives::Dict{Handle,Any}       # the Julia function behind each function that was made for a script
end

"An object of a script. It's kept alive for as long as Julia holds this."
mutable struct Object
  context::Context
  ref::Handle
  Object(c::Context, ref::Handle) = begin
    protect(c, ref)
    finalizer(o -> isopen(o.context) && drop(o.context.ref, o.ref), new(c, ref))
  end
end

# JavaScriptCore frees a value that no script can reach, and it can't see what Julia holds. It does look through the
# stack, so a value in a local variable is safe. A value that's kept in a Julia array or a Ref is kept alive with these.
protect(c::Context, v::Handle) = ccall((:JSValueProtect, LIB), Cvoid, (Handle, Handle), c.ref, v)
unprotect(c::Context, v::Handle) = ccall((:JSValueUnprotect, LIB), Cvoid, (Handle, Handle), c.ref, v)

# Each open context by its JSGlobalContextRef, so that a call from a script finds its Julia functions
const CONTEXTS = Dict{Handle,WeakRef}()
const LAST_CTX_REF = Ref{Handle}(C_NULL)
const LAST_CTX = Ref{WeakRef}(WeakRef(nothing))

# Julia frees a context or an object that nothing holds in whichever task and thread its own memory manager runs, which
# is no place to call JavaScriptCore from. So what's freed is only noted here: a context, with C_NULL, or a value of a
# context. The next call from the main task gives each back to JavaScriptCore.
const DROPPED = Tuple{Handle,Handle}[]
const DROPPING = Threads.SpinLock()

drop(context::Handle, value::Handle) = begin
  lock(DROPPING)
  push!(DROPPED, (context, value))
  unlock(DROPPING)
  nothing
end

"Give back to JavaScriptCore what Julia has freed"
release_dropped() = begin
  isempty(DROPPED) && return
  lock(DROPPING)
  dropped = copy(DROPPED)
  empty!(DROPPED)
  unlock(DROPPING)
  for (context, value) in dropped
    haskey(CONTEXTS, context) || continue   # its context is closed already, and its values went with it
    if value == C_NULL
      delete!(CONTEXTS, context)
      LAST_CTX_REF[] == context && (LAST_CTX_REF[] = C_NULL; LAST_CTX[] = WeakRef(nothing))
      ccall((:JSGlobalContextRelease, LIB), Cvoid, (Handle,), context)
    else
      ccall((:JSValueUnprotect, LIB), Cvoid, (Handle, Handle), context, value)
    end
  end
end

# The pointers that JavaScriptCore calls Julia through: `called` for a script's call, and `stop` for a script that ran too long
const CALLED = Ref{Ptr{Cvoid}}(C_NULL)
const STOP = Ref{Ptr{Cvoid}}(C_NULL)
const SYNC_COLLECT = Ref{Ptr{Cvoid}}(C_NULL)
const MAIN_LOW = Ref{UInt}(0)
const MAIN_HIGH = Ref{UInt}(0)
const EMPTY_STR = Ref{Handle}(C_NULL)
const LENGTH_STR = Ref{Handle}(C_NULL)

"""
A new world of JavaScript. A script in it that runs for longer than `limit`
seconds is stopped. With `limit=nothing`, a script can run for ever.
"""
Context(; limit=10) = begin
  guard()
  # Each context gets a group of its own, which holds its memory, so that closing the context frees all of it.
  # JSGlobalContextCreate would put every context of this program in one group that's never freed: it does that for a
  # program that wasn't built against JavaScriptCore, as Julia's isn't.
  group = ccall((:JSContextGroupCreate, LIB), Handle, ())
  ref = ccall((:JSGlobalContextCreateInGroup, LIB), Handle, (Handle, Handle), group, C_NULL)
  ccall((:JSContextGroupRelease, LIB), Cvoid, (Handle,), group)
  c = finalizer(c -> isopen(c) && drop(c.ref, C_NULL), Context(ref, Dict{Handle,Any}()))
  CONTEXTS[ref] = WeakRef(c)
  limit === nothing || limit!(c, limit)
  c
end

Base.isopen(c::Context) = c.ref != C_NULL

Base.close(c::Context) = begin
  isopen(c) || return
  guard()
  ref = c.ref
  c.ref = C_NULL
  delete!(CONTEXTS, ref)
  LAST_CTX_REF[] == ref && (LAST_CTX_REF[] = C_NULL; LAST_CTX[] = WeakRef(nothing))
  empty!(c.natives)
  ccall((:JSGlobalContextRelease, LIB), Cvoid, (Handle,), ref)
  nothing
end

stop(::Handle, ::Ptr{Cvoid})::Bool = true

"Stop a script of `c` that runs for longer than `seconds`. JavaScriptCore has this, but not in its public headers, so it's used only when it's there."
limit!(c::Context, seconds) = begin
  lib = Base.Libc.Libdl.dlopen(LIB)
  set = Base.Libc.Libdl.dlsym(lib, :JSContextGroupSetExecutionTimeLimit; throw_error=false)
  set === nothing && return false
  group = ccall((:JSContextGetGroup, LIB), Handle, (Handle,), c.ref)
  ccall(set, Cvoid, (Handle, Cdouble, Ptr{Cvoid}, Ptr{Cvoid}), group, Float64(seconds), STOP[], C_NULL)
  true
end

"""
Call the script's function `f` with a promise and its reason each time a
promise fails and no script takes the failure. JavaScriptCore has this, but
not in its public headers, so it's used only when it's there.
"""
unhandled!(c::Context, f::Object) = begin
  set = Base.Libc.Libdl.dlsym(Base.Libc.Libdl.dlopen(LIB), :JSGlobalContextSetUnhandledRejectionCallback; throw_error=false)
  set === nothing && return false
  ccall(set, Cvoid, (Handle, Handle, Ptr{Handle}), c.ref, f.ref, C_NULL)
  true
end

# --- where a script may run ---------------------------------------------------------------

"Where the stack of the code that's running has got to"
frame() = Base.llvmcall(("""
  declare ptr @llvm.frameaddress.p0(i32)
  define i64 @frame() {
    %1 = call ptr @llvm.frameaddress.p0(i32 0)
    %2 = ptrtoint ptr %1 to i64
    ret i64 %2
  }""", "frame"), UInt, Tuple{})

"The low and high addresses of the current OS thread's stack"
thread_stack() = if Sys.iswindows()
  lo, hi = Ref{UInt}(0), Ref{UInt}(0)
  ccall((:GetCurrentThreadStackLimits, "kernel32"), Cvoid, (Ref{UInt}, Ref{UInt}), lo, hi)
  (lo[], hi[])
elseif Sys.islinux()
  about = zeros(UInt8, 64)   # a pthread_attr_t, which has 56 bytes on Intel and 64 on ARM
  ccall(:pthread_getattr_np, Cint, (Culong, Ptr{UInt8}), ccall(:pthread_self, Culong, ()), about)
  low, size = Ref{Ptr{Cvoid}}(C_NULL), Ref{Csize_t}(0)
  ccall(:pthread_attr_getstack, Cint, (Ptr{UInt8}, Ref{Ptr{Cvoid}}, Ref{Csize_t}), about, low, size)
  ccall(:pthread_attr_destroy, Cint, (Ptr{UInt8},), about)
  (UInt(low[]), UInt(low[]) + size[])
else
  thread = ccall(:pthread_self, Ptr{Cvoid}, ())
  top = UInt(ccall(:pthread_get_stackaddr_np, Ptr{Cvoid}, (Ptr{Cvoid},), thread))
  size = ccall(:pthread_get_stacksize_np, Csize_t, (Ptr{Cvoid},), thread)
  (top - size, top)
end

"True when the code that's running is on the stack that its thread started with, which is where JavaScriptCore looks"
athome() = begin
  sp = frame()
  MAIN_LOW[] <= sp < MAIN_HIGH[] && return true
  # On Windows, Julia tasks run on Win32 fibers whose own stack bounds replace the TEB's,
  # so `GetCurrentThreadStackLimits` would always include `sp` even inside `@async`/`@spawn`.
  Sys.iswindows() && return false
  lo, hi = thread_stack()
  lo <= sp < hi
end

"Stop with an error where JavaScriptCore can't be called from. Where it can, give it back what Julia has freed."
guard() = begin
  AVAILABLE[] || error("JavaScriptCore ($LIB) is not available")
  athome() || error("JavaScript can run only in the main task of a thread, not in a task that @async or @spawn made")
  isempty(DROPPED) || release_dropped()
end

# --- strings ------------------------------------------------------------------------------

"True when `s` is pure ASCII with no NUL bytes, so JSStringCreateWithUTF8CString can skip UTF-16 transcoding"
function is_plain_ascii(s::String)
  cu = codeunits(s)
  @inbounds for i in 1:length(cu)
    b = cu[i]
    (b == 0x00 || b >= 0x80) && return false
  end
  true
end

"A JSStringRef of `s`, which the caller releases"
jsstring(s::AbstractString) = begin
  str = s isa String ? s : String(s)
  isempty(str) && return ccall((:JSStringCreateWithUTF8CString, LIB), Handle, (Cstring,), "")
  is_plain_ascii(str) && return ccall((:JSStringCreateWithUTF8CString, LIB), Handle, (Cstring,), str)
  units = transcode(UInt16, str)
  ccall((:JSStringCreateWithCharacters, LIB), Handle, (Ptr{UInt16}, Csize_t), units, length(units))
end

release(s::Handle) = ccall((:JSStringRelease, LIB), Cvoid, (Handle,), s)

"Call `f` with a JSStringRef of `s`"
with(f, s::AbstractString) = begin
  ref = jsstring(s)
  try f(ref) finally release(ref) end
end

"The text of a JSStringRef"
text(s::Handle) = begin
  n = Int(ccall((:JSStringGetLength, LIB), Csize_t, (Handle,), s))
  n == 0 && return ""
  ptr = ccall((:JSStringGetCharactersPtr, LIB), Ptr{UInt16}, (Handle,), s)
  ascii = true
  @inbounds for i in 1:n
    if unsafe_load(ptr, i) >= 0x0080
      ascii = false
      break
    end
  end
  if ascii
    buf = Base.StringVector(n)
    @inbounds for i in 1:n
      buf[i] = unsafe_load(ptr, i) % UInt8
    end
    return String(buf)
  end
  transcode(String, unsafe_wrap(Array, ptr, n))
end

"The text that a script's value is as a string, as `String(value)` in a script gives"
text(c::Context, v::Handle) = begin
  s = ccall((:JSValueToStringCopy, LIB), Handle, (Handle, Handle, Ptr{Handle}), c.ref, v, C_NULL)
  s == C_NULL && return ""
  try text(s) finally release(s) end
end

# --- values -------------------------------------------------------------------------------

"Throw what a script threw, if `exception` holds anything"
check(c::Context, exception::Ref{Handle}) = begin
  v = exception[]
  v == C_NULL && return
  protect(c, v)
  throw(try failure(c, v) finally unprotect(c, v) end)
end

failure(c::Context, v::Handle) = begin
  isobject(c, v) || return ScriptError(text(c, v), "", 0, "")
  field(name) = (x = property(c, v, name); x == C_NULL || isnothing(julia(c, x)) ? "" : text(c, x))
  line = tryparse(Int, field("line"))
  ScriptError(text(c, v), field("sourceURL"), something(line, 0), field("stack"))
end

kind(c::Context, v::Handle) = ccall((:JSValueGetType, LIB), Cint, (Handle, Handle), c.ref, v)
isobject(c::Context, v::Handle) = kind(c, v) == 5

"The property `name` of a script's object, as a JSValueRef, or C_NULL when reading it throws"
property(c::Context, object::Handle, name::AbstractString) =
  with(s -> ccall((:JSObjectGetProperty, LIB), Handle, (Handle, Handle, Handle, Ptr{Handle}), c.ref, object, s, C_NULL), name)

"The Julia value of a script's value"
julia(c::Context, v::Handle) = begin
  k = kind(c, v)
  k <= 1 ? nothing :
  k == 2 ? ccall((:JSValueToBoolean, LIB), Bool, (Handle, Handle), c.ref, v) :
  k == 3 ? ccall((:JSValueToNumber, LIB), Cdouble, (Handle, Handle, Ptr{Handle}), c.ref, v, C_NULL) :
  k == 4 ? text(c, v) :
  k == 5 && ccall((:JSValueIsArray, LIB), Bool, (Handle, Handle), c.ref, v) ? items(c, v) :
  Object(c, v)
end

items(c::Context, array::Handle) = begin
  len_val = ccall((:JSObjectGetProperty, LIB), Handle, (Handle, Handle, Handle, Ptr{Handle}), c.ref, array, LENGTH_STR[], C_NULL)
  n = Int(ccall((:JSValueToNumber, LIB), Cdouble, (Handle, Handle, Ptr{Handle}), c.ref, len_val, C_NULL))
  out = Vector{Any}(undef, n)
  @inbounds for i in 1:n
    out[i] = julia(c, ccall((:JSObjectGetPropertyAtIndex, LIB), Handle, (Handle, Handle, Cuint, Ptr{Handle}), c.ref, array, Cuint(i - 1), C_NULL))
  end
  out
end

"A raw JSValueRef returned directly by a `Raw` function"
struct Value
  ref::Handle
end

"The script's value of a Julia value, as a JSValueRef"
value(c::Context, ::Nothing) = ccall((:JSValueMakeNull, LIB), Handle, (Handle,), c.ref)
value(c::Context, ::Missing) = ccall((:JSValueMakeUndefined, LIB), Handle, (Handle,), c.ref)
value(c::Context, x::Bool) = ccall((:JSValueMakeBoolean, LIB), Handle, (Handle, Bool), c.ref, x)
value(c::Context, x::Real) = ccall((:JSValueMakeNumber, LIB), Handle, (Handle, Cdouble), c.ref, Float64(x))
value(c::Context, x::Union{AbstractString,Symbol,AbstractChar}) = with(s -> ccall((:JSValueMakeString, LIB), Handle, (Handle, Handle), c.ref, s), x isa AbstractString ? x : string(x))
value(c::Context, o::Object) = o.ref
value(::Context, v::Value) = v.ref
value(c::Context, xs::AbstractVector{<:Real}) = begin
  n = length(xs)
  exception = Ref{Handle}(C_NULL)
  if n == 0
    array = ccall((:JSObjectMakeArray, LIB), Handle, (Handle, Csize_t, Ptr{Handle}, Ptr{Handle}), c.ref, 0, C_NULL, exception)
    check(c, exception)
    array == C_NULL && throw(ScriptError("JavaScriptCore made no array", "", 0, ""))
    return array
  end
  refs = Vector{Handle}(undef, n)
  @inbounds for i in 1:n
    refs[i] = ccall((:JSValueMakeNumber, LIB), Handle, (Handle, Cdouble), c.ref, Float64(xs[i]))
  end
  array = GC.@preserve refs ccall((:JSObjectMakeArray, LIB), Handle, (Handle, Csize_t, Ptr{Handle}, Ptr{Handle}), c.ref, Csize_t(n), pointer(refs), exception)
  check(c, exception)
  array == C_NULL && throw(ScriptError("JavaScriptCore made no array", "", 0, ""))
  array
end
value(c::Context, xs::Union{AbstractVector,Tuple}) = begin
  # Once a script has run for longer than its limit, JavaScriptCore makes no array: it gives what stops the script.
  # That happens when a Julia function that the script calls uses up the time, as one that's compiled the first time can.
  exception = Ref{Handle}(C_NULL)
  array = ccall((:JSObjectMakeArray, LIB), Handle, (Handle, Csize_t, Ptr{Handle}, Ptr{Handle}), c.ref, 0, C_NULL, exception)
  check(c, exception)
  array == C_NULL && throw(ScriptError("JavaScriptCore made no array", "", 0, ""))
  for (i, x) in enumerate(xs)
    ccall((:JSObjectSetPropertyAtIndex, LIB), Cvoid, (Handle, Handle, Cuint, Handle, Ptr{Handle}), c.ref, array, i - 1, value(c, x), C_NULL)
  end
  array
end
value(c::Context, d::Union{AbstractDict,NamedTuple}) = begin
  object = ccall((:JSObjectMake, LIB), Handle, (Handle, Handle, Ptr{Cvoid}), c.ref, C_NULL, C_NULL)
  for (name, x) in pairs(d)
    set!(c, object, string(name), value(c, x))
  end
  object
end

"Zero-allocation view of the JSValueRef arguments passed to a `Raw` function"
struct RawArgs <: AbstractVector{Handle}
  ptr::Ptr{Handle}
  len::Int
end
Base.size(a::RawArgs) = (a.len,)
Base.length(a::RawArgs) = a.len
@inline Base.getindex(a::RawArgs, i::Int) = unsafe_load(a.ptr, i)

"A Julia function that a script calls with its values as they are: `f(c, args)`, where `args` holds a JSValueRef of each"
struct Raw{F}
  f::F
end

"A direct C callback (`@cfunction` with JSObjectCallAsFunctionCallback signature) that bypasses `called`"
struct Native
  ptr::Ptr{Cvoid}
end

value(c::Context, n::Native) =
  ccall((:JSObjectMakeFunctionWithCallback, LIB), Handle, (Handle, Handle, Ptr{Cvoid}), c.ref, EMPTY_STR[], n.ptr)

value(c::Context, f::Union{Function,Raw}) = begin
  made = ccall((:JSObjectMakeFunctionWithCallback, LIB), Handle, (Handle, Handle, Ptr{Cvoid}), c.ref, EMPTY_STR[], CALLED[])
  # The function is kept for as long as the context is, since its Julia function is found by where it is
  protect(c, made)
  c.natives[made] = f
  made
end

set!(c::Context, object::Handle, name::AbstractString, v::Handle) = begin
  exception = Ref{Handle}(C_NULL)
  with(s -> ccall((:JSObjectSetProperty, LIB), Cvoid, (Handle, Handle, Handle, Handle, Cuint, Ptr{Handle}), c.ref, object, s, v, 0, exception), name)
  check(c, exception)
end

# --- a script calls Julia -----------------------------------------------------------------

@inline function lookup_context(ctx::Handle)::Context
  gctx = ccall((:JSContextGetGlobalContext, LIB), Handle, (Handle,), ctx)
  if gctx == LAST_CTX_REF[]
    v = LAST_CTX[].value
    v isa Context && return v
  end
  c = CONTEXTS[gctx].value::Context
  LAST_CTX_REF[] = gctx
  LAST_CTX[] = WeakRef(c)
  c
end

# What JavaScriptCore calls when a script calls a function that `value(c, f)` made. Nothing that Julia throws may
# pass through JavaScriptCore, so it's thrown in the script.
called(ctx::Handle, fn::Handle, this::Handle, argc::Csize_t, argv::Ptr{Handle}, exception::Ptr{Handle})::Handle = begin
  c = nothing
  try
    c = lookup_context(ctx)
    f = c.natives[fn]
    n = Int(argc)
    if f isa Raw
      return value(c, f.f(c, RawArgs(argv, n)))
    end
    r = if n == 0
      f()
    elseif n == 1
      f(julia(c, unsafe_load(argv, 1)))
    elseif n == 2
      f(julia(c, unsafe_load(argv, 1)), julia(c, unsafe_load(argv, 2)))
    elseif n == 3
      f(julia(c, unsafe_load(argv, 1)), julia(c, unsafe_load(argv, 2)), julia(c, unsafe_load(argv, 3)))
    elseif n == 4
      f(julia(c, unsafe_load(argv, 1)), julia(c, unsafe_load(argv, 2)), julia(c, unsafe_load(argv, 3)), julia(c, unsafe_load(argv, 4)))
    else
      f(ntuple(i -> julia(c, unsafe_load(argv, i)), n)...)
    end
    value(c, r)
  catch e
    c === nothing && return C_NULL
    message = Ref(value(c, e isa ScriptError ? e.message : sprint(showerror, e)))
    unsafe_store!(exception, ccall((:JSObjectMakeError, LIB), Handle, (Handle, Csize_t, Ptr{Handle}, Ptr{Handle}), c.ref, 1, message, C_NULL))
    ccall((:JSValueMakeUndefined, LIB), Handle, (Handle,), c.ref)
  end
end

# --- what a Raw function reads -------------------------------------------------------------

"The number that a script's value is, as `Number(v)` gives it"
number(c::Context, v::Handle) = ccall((:JSValueToNumber, LIB), Cdouble, (Handle, Handle, Ptr{Handle}), c.ref, v, C_NULL)
"True or false, as `Boolean(v)` gives it"
flag(c::Context, v::Handle) = ccall((:JSValueToBoolean, LIB), Bool, (Handle, Handle), c.ref, v)
"True for null and undefined"
none(c::Context, v::Handle) = kind(c, v) <= 1

# How many bytes each element of each kind of typed array has, by JavaScriptCore's number for the kind
const ELEMENT = (1, 2, 4, 1, 1, 2, 4, 4, 8, 1, 0, 8, 8)

"""
The memory of a typed array or an ArrayBuffer: a pointer to its first byte,
how many bytes it has, and how many bytes each element has. Nothing for any
other value. It's good while the script still holds the array.
"""
bytes(c::Context, v::Handle) = begin
  isobject(c, v) || return nothing
  t = ccall((:JSValueGetTypedArrayType, LIB), Cint, (Handle, Handle, Ptr{Handle}), c.ref, v, C_NULL)
  if t == 9   # an ArrayBuffer
    p = ccall((:JSObjectGetArrayBufferBytesPtr, LIB), Ptr{UInt8}, (Handle, Handle, Ptr{Handle}), c.ref, v, C_NULL)
    n = ccall((:JSObjectGetArrayBufferByteLength, LIB), Csize_t, (Handle, Handle, Ptr{Handle}), c.ref, v, C_NULL)
    return (p, Int(n), 1)
  end
  (0 <= t <= 12 && t != 10) || return nothing
  # The pointer is to the start of the array's buffer, which the array can start into
  p = ccall((:JSObjectGetTypedArrayBytesPtr, LIB), Ptr{UInt8}, (Handle, Handle, Ptr{Handle}), c.ref, v, C_NULL)
  at = ccall((:JSObjectGetTypedArrayByteOffset, LIB), Csize_t, (Handle, Handle, Ptr{Handle}), c.ref, v, C_NULL)
  n = ccall((:JSObjectGetTypedArrayByteLength, LIB), Csize_t, (Handle, Handle, Ptr{Handle}), c.ref, v, C_NULL)
  (p + at, Int(n), ELEMENT[t+1])
end

# --- Julia runs a script ------------------------------------------------------------------

"""
Run the script `code` in `c`, and give the value of its last statement. `name`
is what the script is called in an error, and `line` is the line of its file
that it starts on.
"""
evaluate(c::Context, code::AbstractString; name="", line=1) = begin
  isopen(c) || error("the context is closed")
  guard()
  exception = Ref{Handle}(C_NULL)
  v = with(code) do script
    with(name) do file
      ccall((:JSEvaluateScript, LIB), Handle, (Handle, Handle, Handle, Handle, Cint, Ptr{Handle}), c.ref, script, C_NULL, isempty(name) ? C_NULL : file, line, exception)
    end
  end
  check(c, exception)
  julia(c, v)
end

globals(c::Context) = ccall((:JSContextGetGlobalObject, LIB), Handle, (Handle,), c.ref)

Base.getindex(c::Context, name::AbstractString) = (guard(); julia(c, property(c, globals(c), name)))
Base.setindex!(c::Context, x, name::AbstractString) = (guard(); set!(c, globals(c), name, value(c, x)); x)

Base.getindex(o::Object, name::AbstractString) = (guard(); julia(o.context, property(o.context, o.ref, name)))
Base.setindex!(o::Object, x, name::AbstractString) = (guard(); set!(o.context, o.ref, name, value(o.context, x)); x)

"Call a script's function with Julia values"
(o::Object)(args...) = begin
  c = o.context
  isopen(c) || error("the context is closed")
  guard()
  refs = Handle[]
  exception = Ref{Handle}(C_NULL)
  v = try
    for x in args
      push!(refs, value(c, x))
      protect(c, refs[end])
    end
    ccall((:JSObjectCallAsFunction, LIB), Handle, (Handle, Handle, Handle, Csize_t, Ptr{Handle}, Ptr{Handle}), c.ref, o.ref, C_NULL, length(refs), refs, exception)
  finally
    foreach(r -> unprotect(c, r), refs)
  end
  check(c, exception)
  julia(c, v)
end

"Call the global function `name` of `c` with Julia values"
call(c::Context, name::AbstractString, args...) = begin
  f = c[name]
  f isa Object || error("the script has no function `$name`")
  f(args...)
end

"Ask JavaScriptCore to free what no script can reach"
collect!(c::Context) = begin
  isopen(c) || return
  guard()
  f = SYNC_COLLECT[]
  if f != C_NULL
    ccall(f, Cvoid, (Handle,), c.ref)
  else
    ccall((:JSGarbageCollect, LIB), Cvoid, (Handle,), c.ref)
  end
  nothing
end

"Locate and load `JavaScriptCore.dll` on Windows (including sibling DLLs like `WTF.dll` and ICU)"
load_windows_jsc() = begin
  candidates = String[]
  env_path = get(ENV, "LADDER_JSC_DLL", "")
  isempty(env_path) || push!(candidates, env_path)
  push!(candidates, joinpath(Sys.BINDIR, "JavaScriptCore.dll"))
  push!(candidates, joinpath(homedir(), "ladder-win", "webkit", "JavaScriptCore.dll"))
  pw = joinpath(homedir(), "AppData", "Local", "ms-playwright")
  if isdir(pw)
    for d in sort(readdir(pw); rev=true)
      startswith(d, "webkit-") || continue
      push!(candidates, joinpath(pw, d, "JavaScriptCore.dll"))
    end
  end
  for path in candidates
    isfile(path) || continue
    dir = dirname(path)
    # Add the DLL's folder to the search order so JavaScriptCore.dll resolves WTF.dll and ICU beside it
    ccall((:SetDllDirectoryW, "kernel32"), Cint, (Cwstring,), dir)
    h = Base.Libc.Libdl.dlopen_e(path)
    if h != C_NULL
      return true
    end
  end
  Base.Libc.Libdl.dlopen_e(LIB) != C_NULL
end

"Load WebKitGTK's JavaScriptCore on Linux: the one that a built app has in its own folder, or else the system's"
load_linux_jsc() = begin
  own = joinpath(Sys.BINDIR, "..", "lib", "webkit", LIB)
  # Calls name the library as `LIB`. The system gives them the one that's loaded already, since it has that name.
  isfile(own) && Base.Libc.Libdl.dlopen_e(own) != C_NULL && return true
  Base.Libc.Libdl.dlopen_e(LIB) != C_NULL
end

"""
Have JavaScriptCore halt a thread with signal 40, which nothing else uses. By
default it takes signal 10 on Linux. Julia sends that one to its own threads, as
when it profiles them, and the program would crash in JavaScriptCore.

It reads the number from the environment as its lowest layer, WTF, starts. The
layer above then reads each `JSC_*` variable as a setting, and prints an error
for this one. So the lowest layer starts first, on its own.
"""
take_signal!() = begin
  start = Base.Libc.Libdl.dlsym(Base.Libc.Libdl.dlopen(LIB), :_ZN3WTF10initializeEv; throw_error=false)
  haskey(ENV, "JSC_SIGNAL_FOR_GC") && return nothing
  ENV["JSC_SIGNAL_FOR_GC"] = "40"
  start === nothing && return nothing
  ccall(start, Cvoid, ())
  delete!(ENV, "JSC_SIGNAL_FOR_GC")
  nothing
end

"Set a `JSC_*` environment variable where both Julia and JavaScriptCore's C runtime (`getenv`) see it."
set_jsc_env(k::String, v::String) = begin
  haskey(ENV, k) && return
  ENV[k] = v
  # On Windows, Julia's `ENV` calls Win32 `SetEnvironmentVariableW`, which doesn't update
  # `ucrtbase`'s cached `environ` read by `getenv()` inside `JavaScriptCore.dll`.
  if Sys.iswindows()
    try
      ccall((:_wputenv_s, "ucrtbase"), Cint, (Cwstring, Cwstring), k, v)
    catch
    end
  end
  nothing
end

# A pointer to a Julia function is made when the program starts: one that's made while this file is compiled is no good later
__init__() = begin
  AVAILABLE[] = false
  # To stop a script that runs too long, JavaScriptCore by default halts the thread from another thread and changes
  # the code that it's running. In a Julia program that never returns: the thread waits for ever. With this setting
  # the script itself looks, each time round a loop, whether it has to stop. It has to be set before the first context
  # is made. A loop of 300 million steps took 0.37 s with it and 0.31 s without.
  set_jsc_env("JSC_usePollingTraps", "1")
  # JavaScriptCore's collector runs on a background thread by default and halts this thread at any time to scan its
  # stack. When Julia is running an @async task on a heap stack above this thread's OS stack, the scan length
  # underflows and JavaScriptCore aborts with out-of-memory. Collecting synchronously keeps scanning inside calls
  # where `guard` has already checked the stack.
  set_jsc_env("JSC_useConcurrentGC", "0")
  ok = Sys.isapple() ? true : Sys.iswindows() ? load_windows_jsc() : load_linux_jsc()
  ok || return nothing
  Sys.islinux() && take_signal!()
  lib = Base.Libc.Libdl.dlopen_e(LIB)
  if lib != C_NULL
    # Even with JSC_useConcurrentGC=0, JSC's Eden/Full GCActivityCallback run-loop timers call Heap::collectAsync,
    # waking the background JSC Heap Collector Thread during Cocoa/GLFW event polling. Disable the GC timers before
    # any context group is created so collection only runs synchronously inside guarded JSC calls.
    disable = Base.Libc.Libdl.dlsym(lib, :JSDisableGCTimer; throw_error=false)
    disable === nothing || ccall(disable, Cvoid, ())
    sync = Base.Libc.Libdl.dlsym(lib, :JSSynchronousGarbageCollectForDebugging; throw_error=false)
    SYNC_COLLECT[] = sync === nothing ? C_NULL : sync
  else
    SYNC_COLLECT[] = C_NULL
  end
  lo, hi = thread_stack()
  MAIN_LOW[] = lo
  MAIN_HIGH[] = hi
  EMPTY_STR[] = ccall((:JSStringCreateWithUTF8CString, LIB), Handle, (Cstring,), "")
  LENGTH_STR[] = ccall((:JSStringCreateWithUTF8CString, LIB), Handle, (Cstring,), "length")
  CALLED[] = @cfunction(called, Handle, (Handle, Handle, Handle, Csize_t, Ptr{Handle}, Ptr{Handle}))
  STOP[] = @cfunction(stop, Bool, (Handle, Ptr{Cvoid}))
  AVAILABLE[] = true
end

export Context, Object, ScriptError, Raw, Native, Value, evaluate, call
