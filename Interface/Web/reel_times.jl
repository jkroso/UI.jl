# How long each picture of a moving picture file shows, and how many times the
# file runs, as its bytes say it. On a Mac, macOS says it. FFmpeg reads the
# pictures themselves on Windows and Linux, but it gives the times of some
# kinds of file and the runs of none.
#
#     shows, runs = timing(bytes)     # seconds for each picture, and how many times they run: Inf for ever

number(bytes, at, n) = sum(Int(bytes[at+i-1]) << (8 * (i - 1)) for i in 1:n)        # the lowest byte first
big_number(bytes, at, n) = foldl((sum, i) -> sum << 8 | Int(bytes[at+i-1]), 1:n; init=0)

"The times of the GIF, PNG or WebP file `bytes`, as far as they can be read. A file that says nothing of its runs runs once."
timing(bytes::Vector{UInt8}) = begin
  shows = Float64[]
  runs = Ref(1.0)
  try
    bytes[1] == UInt8('G') ? gif_times!(shows, runs, bytes) : bytes[1] == 0x89 ? png_times!(shows, runs, bytes) : webp_times!(shows, runs, bytes)
  catch e
    e isa BoundsError || rethrow()   # the file ends too soon. What was read before that is right.
  end
  (shows, runs[])
end

"The place after the small blocks that start at `at`. Each says how long it is, and one of 0 is the last."
after_blocks(bytes, at) = begin
  while bytes[at] != 0
    at += bytes[at] + 1
  end
  at + 1
end

gif_times!(shows, runs, bytes) = begin
  table(flags) = flags & 0x80 == 0 ? 0 : 3 << ((flags & 7) + 1)   # how many bytes a list of colours takes
  at = 14 + table(bytes[11])
  long = 0.0
  while true
    kind = bytes[at]
    if kind == 0x21 && bytes[at+1] == 0xf9
      long = number(bytes, at + 4, 2) / 100
      at = after_blocks(bytes, at + 2)
    elseif kind == 0x21
      # NETSCAPE2.0 says how many more times it runs after the first, and 0 for ever
      if bytes[at+1] == 0xff && bytes[at+2] == 11 && view(bytes, at+3:at+10) == codeunits("NETSCAPE") && bytes[at+14] == 3 && bytes[at+15] == 1
        n = number(bytes, at + 16, 2)
        runs[] = n == 0 ? Inf : n + 1.0
      end
      at = after_blocks(bytes, at + 2)
    elseif kind == 0x2c
      push!(shows, long)
      long = 0.0
      at = after_blocks(bytes, at + 11 + table(bytes[at+9]))
    else
      break
    end
  end
end

png_times!(shows, runs, bytes) = begin
  at = 9
  while at + 8 <= length(bytes)
    size, kind = big_number(bytes, at, 4), String(bytes[at+4:at+7])
    if kind == "acTL"
      n = big_number(bytes, at + 12, 4)
      runs[] = n == 0 ? Inf : Float64(n)
    elseif kind == "fcTL"
      over, under = big_number(bytes, at + 28, 2), big_number(bytes, at + 30, 2)
      push!(shows, over / (under == 0 ? 100 : under))
    elseif kind == "IEND"
      break
    end
    at += size + 12
  end
end

webp_times!(shows, runs, bytes) = begin
  at = 13
  while at + 8 <= length(bytes)
    kind, size = String(bytes[at:at+3]), number(bytes, at + 4, 4)
    if kind == "ANIM"
      n = number(bytes, at + 12, 2)
      runs[] = n == 0 ? Inf : Float64(n)
    elseif kind == "ANMF"
      push!(shows, number(bytes, at + 20, 3) / 1000)
    end
    at += 8 + size + isodd(size)
  end
end

export timing
