# frozen_string_literal: true

require "cgi"
require "date"
require "time"

# 站点 sitemap 生成器
#
# 生成 /sitemap.xml，覆盖：
#   - 所有输出集合（iphone-wallpaper / ipad-wallpaper / tutorial）的文档，
#     包括默认语言（英语，根路径）文档与 multilang_generator 克隆出的各语言页面；
#   - site.posts 文章；
#   - 普通页面与标签页（排除 404 / feed / 资源文件及显式声明排除的页面）。
#
# 同时为每个页面输出 xhtml:link hreflang 多语言 alternates，
# 并使用源文件 mtime / 文档日期作为 lastmod（而非构建时间）。
#
# 优先级 :lowest，确保在 tag_generator 与 multilang_generator 之后运行，
# 从而把生成的语言克隆页也纳入 sitemap。
module Jekyll
  class SitemapGenerator < Generator
    safe true
    priority :lowest

    # 各类型页面的 [changefreq, priority]
    META = {
      home:      ["daily",   "1.0"],
      wallpaper: ["weekly",  "0.8"],
      month:     ["weekly",  "0.7"],
      post:      ["monthly", "0.7"],
      tutorial:  ["monthly", "0.7"],
      tag:       ["weekly",  "0.6"],
      tag_index: ["weekly",  "0.6"],
      page:      ["monthly", "0.5"],
    }.freeze

    def generate(site)
      @site     = site
      @origin   = site_origin
      @prefixes = (site.data["languages"] || []).map { |l| l["prefix"].to_s }.reject(&:empty?)

      entries = collect_entries
      entries = entries.uniq { |e| e[:loc] }.sort_by { |e| e[:loc] }
      @locs = entries.each_with_object({}) { |e, h| h[e[:loc]] = true }

      page = Jekyll::PageWithoutAFile.new(site, site.source, "", "sitemap.xml")
      page.content = render(entries)
      page.data["layout"] = nil
      page.data["sitemap"] = { "exclude" => "yes" }
      page.data["render_with_liquid"] = false
      site.pages << page
    end

    private

    def site_origin
      url = @site.config["url"].to_s
      return url.chomp("/") unless url.empty?

      domain = @site.config["domain"].to_s.chomp("/")
      domain.empty? ? "" : "https://#{domain}"
    end

    def collect_entries
      entries = []

      all_documents.each do |doc|
        next if skip_document?(doc)

        entries << build_entry(doc.url, doc.data, doc.path)
      end

      @site.pages.each do |page|
        next if skip_page?(page)

        entries << build_entry(page.url, page.data, page_file_path(page))
      end

      fill_clone_lastmod(entries) if entries.any?
      entries
    end

    def all_documents
      docs = @site.posts.docs.dup
      @site.collections.each do |name, coll|
        next if name == "posts"
        next unless coll.metadata["output"]

        docs.concat(coll.docs)
      end
      docs
    end

    def skip_document?(doc)
      data = doc.data
      return true unless doc.write?
      return true if data["published"] == false
      return true if data["sitemap"] == false || data.dig("sitemap", "exclude") == "yes"
      return true if data["noindex"] == true

      false
    end

    def skip_page?(page)
      data = page.data
      return true unless page.output_ext == ".html"
      return true if %w(/404.html /feed.xml /sitemap.xml).include?(page.url)
      return true if data["sitemap"] == false || data.dig("sitemap", "exclude") == "yes"
      return true if data["noindex"] == true

      false
    end

    # 普通页面返回源文件绝对路径；语言克隆页没有源文件，返回 nil。
    def page_file_path(page)
      path = page.path.to_s
      return nil if path.empty?

      absolute = File.expand_path(path, @site.source)
      File.file?(absolute) ? absolute : nil
    end

    def build_entry(url, data, source_path)
      loc = normalize_loc(url)
      {
        loc:        loc,
        lastmod:    resolve_lastmod(data, source_path),
        alternates: data["alternates"] || [],
        type:       classify(loc),
        source:     !source_path.nil?,
      }
    end

    def normalize_loc(url)
      loc = url.to_s
      loc = "/#{loc}" unless loc.start_with?("/")
      loc.sub(%r{index\.html\z}, "")
    end

    def resolve_lastmod(data, source_path)
      explicit = data.dig("sitemap", "lastmod") || data["last_modified"]
      return normalize_time(explicit) if explicit

      times = []
      times << File.mtime(source_path) if source_path && File.file?(source_path)
      times << normalize_time(data["date"]) if data["date"]
      times.max
    end

    # 语言克隆页与源文档共用同一份内容：按其去掉语言前缀后的 URL 继承源文件的 mtime。
    def fill_clone_lastmod(entries)
      mtime_by_loc = {}
      entries.each do |entry|
        mtime_by_loc[entry[:loc]] = entry[:lastmod] if entry[:source] && entry[:lastmod]
      end

      entries.each do |entry|
        base = strip_prefix(entry[:loc])
        inherited = mtime_by_loc[base]
        entry[:lastmod] = inherited if inherited && !entry[:source]
        entry[:lastmod] ||= @site.time
      end
    end

    def strip_prefix(loc)
      @prefixes.each do |prefix|
        next unless loc == prefix || loc.start_with?("#{prefix}/")

        stripped = loc[prefix.length..] || ""
        return stripped.empty? ? "/" : stripped
      end
      loc
    end

    def classify(loc)
      path = strip_prefix(loc)

      return :home if path == "/" || path.empty?
      return :tag_index if path == "/tags/"
      return :tag if path.start_with?("/tag/")
      return :tutorial if path.start_with?("/tutorial/")
      return :month if path.match?(%r{\A/(iphone|ipad)-wallpaper/\d{4}/\d{2}/?\z})
      return :wallpaper if path.start_with?("/iphone-wallpaper/", "/ipad-wallpaper/")
      return :post if path.match?(%r{\A/\d{4}/})

      :page
    end

    def normalize_time(value)
      case value
      when Time then value
      when DateTime then value.to_time
      when Date then value.to_time
      when String
        begin
          Time.parse(value)
        rescue ArgumentError
          @site.time
        end
      else
        value.respond_to?(:to_time) ? value.to_time : @site.time
      end
    end

    def render(entries)
      xml = +%(<?xml version="1.0" encoding="UTF-8"?>\n)
      xml << %(<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" )
      xml << %(xmlns:xhtml="http://www.w3.org/1999/xhtml">\n)

      entries.each do |entry|
        changefreq, priority = META.fetch(entry[:type], META[:page])

        xml << "  <url>\n"
        xml << "    <loc>#{escape(@origin + entry[:loc])}</loc>\n"
        xml << "    <lastmod>#{entry[:lastmod].xmlschema}</lastmod>\n"
        xml << "    <changefreq>#{changefreq}</changefreq>\n"
        xml << "    <priority>#{priority}</priority>\n"

        alternates = entry[:alternates].select do |alt|
          alt["url"] && alt["hreflang"] && @locs[normalize_loc(alt["url"])]
        end
        alternates = alternates.uniq { |alt| alt["hreflang"] }
        unless alternates.empty?
          alternates.each do |alt|
            href = "#{@origin}#{normalize_loc(alt['url'])}"
            xml << %(    <xhtml:link rel="alternate" hreflang="#{escape(alt['hreflang'])}" href="#{escape(href)}"/>\n)
          end

          default_alt = alternates.find { |alt| alt["hreflang"].to_s == "en" }
          if default_alt
            href = "#{@origin}#{normalize_loc(default_alt['url'])}"
            xml << %(    <xhtml:link rel="alternate" hreflang="x-default" href="#{escape(href)}"/>\n)
          end
        end

        xml << "  </url>\n"
      end

      xml << "</urlset>\n"
      xml
    end

    def escape(value)
      CGI.escapeHTML(value.to_s)
    end
  end
end
