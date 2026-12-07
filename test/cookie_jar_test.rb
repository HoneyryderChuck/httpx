# frozen_string_literal: true

require_relative "test_helper"

class CookieJarTest < Minitest::Test
  def test_plugin_cookies_make_jar
    session = HTTPX.plugin(:cookies)
    assert session.make_jar.is_a?(HTTPX::Plugins::Cookies::Jar)
    cookie = HTTPX::Plugins::Cookies::Cookie.new("a", "b")
    assert session.make_jar({ "a" => "b" }).each.to_a == [cookie]
  end

  def test_plugin_cookies_jar
    HTTPX.plugin(:cookies) # force loading the modules

    # Test special cases
    special_jar = HTTPX::Plugins::Cookies::Jar.new
    special_jar.parse(%(a="b"; Path=/, c=d; Path=/, e="f\\"; \\"g"))
    cookies = special_jar[jar_cookies_uri]
    assert(cookies.one? { |cookie| cookie.name == "a" && cookie.value == "b" })
    assert(cookies.one? { |cookie| cookie.name == "c" && cookie.value == "d" })
    assert(cookies.one? { |cookie| cookie.name == "e" && cookie.value == "f\"; \"g" })

    # Test secure parameter
    secure_jar = HTTPX::Plugins::Cookies::Jar.new
    secure_jar.parse(%(a=b; Path=/; Secure))
    assert !secure_jar[jar_cookies_uri(scheme: "https")].empty?, "cookie jar should contain the secure cookie"
    assert secure_jar[jar_cookies_uri(scheme: "http")].empty?, "cookie jar should not contain the secure cookie"

    # Test path parameter
    path_jar = HTTPX::Plugins::Cookies::Jar.new
    path_jar.parse(%(a=b; Path=/cookies))
    assert path_jar[jar_cookies_uri("/")].empty?
    assert !path_jar[jar_cookies_uri("/cookies")].empty?
    assert !path_jar[jar_cookies_uri("/cookies/set")].empty?

    # Test expires
    maxage_jar = HTTPX::Plugins::Cookies::Jar.new
    maxage_jar.parse(%(a=b; Path=/; Max-Age=2))
    assert !maxage_jar[jar_cookies_uri].empty?
    sleep 3
    assert maxage_jar[jar_cookies_uri].empty?

    expires_jar = HTTPX::Plugins::Cookies::Jar.new
    expires_jar.parse(%(a=b; Path=/; Expires=Sat, 02 Nov 2019 15:24:00 GMT))
    assert expires_jar[jar_cookies_uri].empty?

    # regression test
    rfc2616_expires_jar = HTTPX::Plugins::Cookies::Jar.new
    rfc2616_expires_jar.parse(%(a=b; Path=/; Expires=Fri, 17-Feb-2033 12:43:41 GMT))
    assert !rfc2616_expires_jar[jar_cookies_uri].empty?

    # Test domain
    domain_jar = HTTPX::Plugins::Cookies::Jar.new
    domain_jar.parse(%(a=b; Path=/; Domain=.google.com))
    assert domain_jar[jar_cookies_uri].empty?
    assert !domain_jar[URI("http://www.google.com/")].empty?

    ipv4_domain_jar = HTTPX::Plugins::Cookies::Jar.new
    ipv4_domain_jar.parse(%(a=b; Path=/; Domain=137.1.0.12))
    assert ipv4_domain_jar[URI("http://www.google.com/")].empty?
    assert !ipv4_domain_jar[URI("http://137.1.0.12/")].empty?

    ipv6_domain_jar = HTTPX::Plugins::Cookies::Jar.new
    ipv6_domain_jar.parse(%(a=b; Path=/; Domain=[fe80::1]))
    assert ipv6_domain_jar[URI("http://www.google.com/")].empty?
    assert !ipv6_domain_jar[URI("http://[fe80::1]/")].empty?

    # Test duplicate
    dup_jar = HTTPX::Plugins::Cookies::Jar.new
    dup_jar.parse(%(a=c, a=a, a=b))
    cookies = dup_jar[jar_cookies_uri]
    assert cookies.size == 1, "should only have kept one of the received \"a\" cookies"
    cookie = cookies.first
    assert cookie.name == "a", "unexpected name"
    assert cookie.value == "b", "unexpected value, should have been \"b\", instead it's \"#{cookie.value}\""
  end

  def test_plugin_cookies_jar_parse_with_uri
    HTTPX.plugin(:cookies) # force loading the modules

    origin = URI("http://www.example.com/")

    # without domain
    jar = HTTPX::Plugins::Cookies::Jar.new
    jar.parse(%(a=b; Path=/), origin)
    assert jar[URI("http://www.example.com/")].map(&:to_s) == %w[a=b]
    assert jar[URI("http://sub.www.example.com/")].empty?
    assert jar[URI("http://example.com/")].empty?
    assert jar[URI("http://other.com/")].empty?

    # with a parent domain
    jar = HTTPX::Plugins::Cookies::Jar.new
    jar.parse(%(a=b; Path=/; Domain=example.com), origin)
    assert jar[URI("http://www.example.com/")].map(&:to_s) == %w[a=b]
    assert jar[URI("http://sub.example.com/")].map(&:to_s) == %w[a=b]
    assert jar[URI("http://example.com/")].map(&:to_s) == %w[a=b]
    assert jar[URI("http://other.com/")].empty?

    # leading dot is ignored
    jar = HTTPX::Plugins::Cookies::Jar.new
    jar.parse(%(a=b; Path=/; Domain=.example.com), origin)
    assert jar[URI("http://sub.example.com/")].map(&:to_s) == %w[a=b]

    # domains the host doesn't domain-match
    jar = HTTPX::Plugins::Cookies::Jar.new
    jar.parse(%(a=b; Path=/; Domain=other.com, c=d; Path=/; Domain=sub.www.example.com, e=f; Path=/; Domain=com), origin)
    assert jar.each.to_a.empty?

    # IP addresses only match themselves
    jar = HTTPX::Plugins::Cookies::Jar.new
    jar.parse(%(a=b; Path=/; Domain=0.0.1, c=d; Path=/; Domain=127.0.0.1, e=f; Path=/), URI("http://127.0.0.1/"))
    assert jar[URI("http://127.0.0.1/")].map(&:to_s) == %w[c=d e=f]
    assert jar[URI("http://localhost/")].empty?
  end

  def test_plugin_cookies_jar_merge
    HTTPX.plugin(:cookies) # force loading the modules

    jar = HTTPX::Plugins::Cookies::Jar.new
    assert jar.each.to_a == []
    assert jar.merge("a" => "b").each.map { |c| [c.name, c.value] } == [%w[a b]]
    assert jar.merge([HTTPX::Plugins::Cookies::Cookie.new("a", "b")]).each.map { |c| [c.name, c.value] } == [%w[a b]]
    assert jar.merge([{ name: "a", value: "b" }]).each.map { |c| [c.name, c.value] } == [%w[a b]]
  end

  def test_plugins_cookies_cookie
    HTTPX.plugin(:cookies) # force loading the modules

    # match against uris
    acc_c1 = HTTPX::Plugins::Cookies::Cookie.new("a", "b")
    assert acc_c1.send(:acceptable_from_uri?, "https://www.google.com")
    acc_c2 = HTTPX::Plugins::Cookies::Cookie.new("a", "b", domain: ".google.com")
    assert acc_c2.send(:acceptable_from_uri?, "https://www.google.com")
    assert !acc_c2.send(:acceptable_from_uri?, "https://nghttp2.org")
    acc_c3 = HTTPX::Plugins::Cookies::Cookie.new("a", "b", domain: "google.com")
    assert !acc_c3.send(:acceptable_from_uri?, "https://www.google.com")

    # quoting funny characters
    sch_cookie = HTTPX::Plugins::Cookies::Cookie.new("Bar", "value\"4")
    assert sch_cookie.cookie_value == %(Bar="value\\"4")

    # sorting
    c1 = HTTPX::Plugins::Cookies::Cookie.new("a", "b")
    c2 = HTTPX::Plugins::Cookies::Cookie.new("a", "bc")
    assert [c2, c1].sort == [c1, c2]

    c3 = HTTPX::Plugins::Cookies::Cookie.new("a", "b", path: "/cookies")
    assert [c3, c2, c1].sort == [c3, c1, c2]

    c4 = HTTPX::Plugins::Cookies::Cookie.new("a", "b", created_at: (Time.now - (60 * 60 * 24)))
    assert [c4, c3, c2, c1].sort == [c3, c4, c1, c2]
  end

  def test_plugin_cookies_jar_get
    HTTPX.plugin(:cookies) # force loading the modules

    cookie = HTTPX::Plugins::Cookies::Cookie.new("a", "b")
    # get by name
    jar = HTTPX::Plugins::Cookies::Jar.new({ "a" => "b" })
    assert jar.get("a") == cookie
    assert jar.get("b").nil?
    # get by option
    assert jar.get({ name: "a" }) == cookie
    assert jar.get({ name: "a", value: "b" }) == cookie
    assert jar.get({ name: "a", value: "b", foo: "bar" }).nil?
    assert jar.get({ name: "a", value: "c" }).nil?
  end

  def test_plugin_cookies_jar_get_all
    HTTPX.plugin(:cookies) # force loading the modules

    cookie = HTTPX::Plugins::Cookies::Cookie.new("a", "b")
    cookie2 = HTTPX::Plugins::Cookies::Cookie.new("a", "c")
    # get by name
    jar = HTTPX::Plugins::Cookies::Jar.new([%w[a b], %w[a c]])
    assert jar.get_all("a") == [cookie, cookie2]
    assert jar.get_all("b").empty?
    # get by option
    assert jar.get_all({ name: "a" }) == [cookie, cookie2]
    assert jar.get_all({ name: "a", value: "b" }) == [cookie]
    assert jar.get_all({ name: "a", value: "b", foo: "bar" }).empty?
  end

  def test_plugin_cookies_jar_set
    HTTPX.plugin(:cookies) # force loading the modules

    cookie = HTTPX::Plugins::Cookies::Cookie.new("a", "b")
    # set by name
    jar = HTTPX::Plugins::Cookies::Jar.new
    jar.set("a", "b")
    assert jar.each.to_a == [cookie]

    # set by option
    jar = HTTPX::Plugins::Cookies::Jar.new
    jar.set({ name: "a", value: "b" })
    assert jar.each.to_a == [cookie]

    # set by cookie
    jar = HTTPX::Plugins::Cookies::Jar.new
    jar.set(cookie)
    jar.each.to_a
    [cookie]

    # errors
    jar = HTTPX::Plugins::Cookies::Jar.new
    assert_raises(ArgumentError) { jar.set("a") }
    assert_raises(ArgumentError) { jar.set({ name: "a", value: "b" }, "c") }
    assert_raises(ArgumentError) { jar.set(cookie, "c") }
  end

  # deprecated
  def test_plugin_cookies_jar_add
    HTTPX.plugin(:cookies) # force loading the modules

    cookie = HTTPX::Plugins::Cookies::Cookie.new("a", "b")

    # set by cookie
    jar = HTTPX::Plugins::Cookies::Jar.new
    jar.add(cookie)
    jar.each.to_a
    [cookie]
  end

  def test_plugin_cookies_jar_delete
    HTTPX.plugin(:cookies) # force loading the modules

    cookie = HTTPX::Plugins::Cookies::Cookie.new("a", "b")

    # Delete itself
    jar = HTTPX::Plugins::Cookies::Jar.new([cookie])
    assert jar.each.to_a == [cookie]
    jar.delete(cookie)
    assert jar.each.to_a.empty?

    # Delete by name
    jar = HTTPX::Plugins::Cookies::Jar.new({ "a" => "b" })
    assert jar.each.to_a == [cookie]
    jar.delete("a")
    assert jar.each.to_a.empty?

    # Delete by option
    jar = HTTPX::Plugins::Cookies::Jar.new({ "a" => "b" })
    assert jar.each.to_a == [cookie]
    jar.delete({ name: "a" })
    assert jar.each.to_a.empty?

    # Deleting cookies not in the jar is a noop
    jar = HTTPX::Plugins::Cookies::Jar.new({ "a" => "b" })
    assert jar.each.to_a == [cookie]
    jar.delete("x")
    assert jar.each.to_a == [cookie]
  end

  private

  def jar_cookies_uri(path = "/cookies", scheme: "http")
    URI("#{scheme}://example.com#{path}")
  end
end
