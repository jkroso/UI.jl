# Tests for the addresses of files. Run them with `julia --project=. Interface/Web/url_test.jl`.

@use Test: @test, @testset
@use "./url" file_path file_url iswhole
@use "./files" => Fetch

@testset "the address of a file, and its path again" begin
  for (path, url) in ("/Users/sam/a b.html" => "file:///Users/sam/a%20b.html", "/é/50% #1?.html" => "file:///é/50%25%20%231%3F.html")
    @test file_url(path; windows=false) == url
    @test file_path(url; windows=false) == path
    @test iswhole(path; windows=false)
  end
  for (path, url) in ("C:\\Users\\sam\\a b.html" => "file:///C:/Users/sam/a%20b.html", "\\\\server\\folder\\a.html" => "file://server/folder/a.html")
    @test file_url(path; windows=true) == url
    @test file_path(url; windows=true) == path
    @test iswhole(path; windows=true) && !iswhole(path; windows=false)
  end
  @test file_url("C:/Users/sam/a.html"; windows=true) == "file:///C:/Users/sam/a.html"
  @test file_path("file:///Users/sam/caf%C3%A9.html"; windows=false) == "/Users/sam/café.html"
  @test file_path("file://localhost/a.html#top"; windows=false) == "/a.html"
  # On a Mac and on Linux, no other computer's name has a meaning in the address of a file
  @test file_path("file://server/folder/a.html"; windows=false) === nothing
  @test file_path("https://example.com/a.html"; windows=true) === nothing
  @test !iswhole("a/b.html"; windows=true) && !iswhole("mailto:sam@example.com"; windows=true) && !iswhole("c:a.html"; windows=true)
end

@testset "a page has no file of another computer, unless it's from there" begin
  @test Fetch.sharer("\\\\Server\\folder\\a.html"; windows=true) == Fetch.sharer("//server/folder/a.html"; windows=true) == "server"
  @test Fetch.sharer("C:\\a.html"; windows=true) == "" == Fetch.sharer("//server/a"; windows=false)
  here = file_url(joinpath(tempdir(), "page.html"))
  @test Fetch.allowed(file_url(joinpath(tempdir(), "a.png")), here) && Fetch.allowed("https://example.com/a.png", here)
  @test !Fetch.allowed(here, "https://example.com/") && !Fetch.allowed(here, "")
  if Sys.iswindows()
    there = "file://server/folder/page.html"
    @test !Fetch.allowed("file://server/folder/a.png", here) && !Fetch.allowed("file:////server/folder/a.png", here)
    @test !Fetch.allowed("\\\\server\\folder\\a.png", here) && !Fetch.allowed("file:///%3F%3F/UNC/server/folder/a.png", here)
    @test Fetch.allowed("file://server/folder/a.png", there) && Fetch.allowed(here, there)
  end
end
