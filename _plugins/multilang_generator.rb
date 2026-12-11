# frozen_string_literal: true

# 多语言生成器
#
# 现有站点是"单 URL、单文件内混排多语言"结构：每篇壁纸文章的正文用
# `{% include wallpage-action-XX.md %}` 作为语言分隔标记，把英语 / 繁体 / 印地语 /
# 日语 / 简体 / 韩语 等片段拼接在同一个 markdown 文件里。
#
# 本生成器在构建时：
#   1. 按标记把每篇文章拆成各语言独立片段；
#   2. 默认语言（英语）沿用原始 URL（根路径），正文只保留英语片段（去掉其它语言）；
#   3. 其它语言生成带前缀的独立页面（/zh/、/tw/、/ja/、/hi/、/ko/），
#      源站缺少对应语言片段时回退到英语正文并标记 translation_missing；
#      源站完全没有该语言内容时输出占位提示；
#   4. 首页、关于、标签、教程、月份索引等页面同样克隆出各语言带前缀版本；
#   5. 为每个页面写入 lang / lang_prefix / html_lang / alternates，供模板与 hreflang 使用。
module Jekyll
  # 直接以内容与 data 构造的页面（不读取源文件）。
  class MultilangPage < Jekyll::Page
    def initialize(site, content, data)
      @site = site
      @base = site.source
      @dir  = ""
      @name = "index.html"
      process(@name)
      self.data = data
      self.content = content
    end

    # 所有克隆页的 @name 均为 "index.html"，若沿用 Jekyll::Page#path 会得到相同的
    # 相对路径，而 Jekyll 的 Liquid 模板缓存以 path 为键（renderer.rb 调用
    # site.liquid_renderer.file(path)），会导致后续克隆页复用首个页面解析出的模板，
    # 正文互相串台。这里以各页唯一的 permalink 作为 path，确保模板缓存键各不相同。
    def path
      data["permalink"] || relative_path
    end

    # 克隆页的内容是 markdown 源码（含 {% include %} 等 liquid 标签），
    # 但 @name 为 "index.html"，Jekyll 默认不对 .html 页面应用 markdown converter。
    # 覆盖 extname 使其返回 ".md"，让 Jekyll::Renderer#converters 匹配到
    # markdown converter，从而在渲染管道中正确执行 markdown → HTML 转换。
    def extname
      ".md"
    end
  end

  class MultilangGenerator < Generator
    safe true
    priority :low

    MARKER_RE   = /\{%\s*include\s+wallpage-action-([a-z]+)\.md\s*%\}/
    HEADING_RE  = /\A\#{1,2}\s/ # 文章段落标题（"# " 或 "## " 加空格），用于与 "#tag" 话题行区分
    WALLPAPER_COLLECTIONS = %w(iphone-wallpaper ipad-wallpaper).freeze
    ARTICLE_LAYOUTS       = %w(post-wallpaper post-wallpaper-ipad).freeze
    MONTH_LAYOUTS         = %w(iphone_month ipad_month).freeze
    STATIC_URLS           = ["/", "/about/", "/apps/", "/tags/"].freeze

    def generate(site)
      @site = site
      @langs = site.data["languages"] || []
      return if @langs.empty?

      @default  = @langs.find { |l| l["code"] == "en" } || @langs.first
      @others   = @langs.reject { |l| l["code"] == @default["code"] }
      @prefixes = @langs.map { |l| l["prefix"].to_s }.reject(&:empty?)
      @i18n     = site.data["i18n"] || {}

      localize_articles
      localize_month_pages
      localize_other_docs
      localize_pages
    end

    private

    # ---------- 壁纸文章：按语言拆分 ----------
    def localize_articles
      WALLPAPER_COLLECTIONS.each do |coll_name|
        coll = @site.collections[coll_name]
        next unless coll

        coll.docs.each do |doc|
          next unless ARTICLE_LAYOUTS.include?(doc.data["layout"].to_s)

          url        = doc.url
          alternates = build_alternates(url)
          content    = doc.content.to_s

          sections   = split_sections(content)

          if sections.empty?
            # 未分语言的单语文章：仅打上默认语言标记。
            mark_default(doc, url, alternates)
            next
          end

          default_body = sections[@default["marker"].to_s] || sections.values.first

          # 默认（英语）页面保留原 URL，正文替换为英语片段。
          doc.content = default_body
          mark_default(doc, url, alternates)

          # 把各语言标题（取自正文小标题）挂到英语 doc 上，供首页各语言网格展示本地化标题。
          # 键为语言代码（en/sc/tc/jp/in/ko），值为该语言标题；缺译的沿用英语标题。
          doc.data["localized_titles"] = localized_titles(sections, default_body)

          @others.each do |lang|
            body, missing = section_for(lang, sections, default_body)
            next if body.nil?

            data = doc.data.dup
            data["date"]                = doc.date
            data["lang"]                = lang["code"]
            data["lang_prefix"]         = lang["prefix"]
            data["html_lang"]           = lang["html_lang"]
            data["collection"]          = coll_name
            data["permalink"]           = "#{lang["prefix"]}#{url}"
            data["alternates"]          = alternates
            data["translation_missing"] = missing
            # 标题取自该语言正文段落的小标题（# No.日期 主题），而非沿用英语 frontmatter 标题
            data["title"] = extract_title(body) || doc.data["title"]

            @site.pages << MultilangPage.new(@site, body, data)
          end
        end
      end
    end

    # ---------- 月份索引页（_iphone-wallpaper/YYYY/MM/index.html）：整页克隆 ----------
    def localize_month_pages
      WALLPAPER_COLLECTIONS.each do |coll_name|
        coll = @site.collections[coll_name]
        next unless coll

        coll.docs.each do |doc|
          next unless MONTH_LAYOUTS.include?(doc.data["layout"].to_s)

          clone_object(doc, doc.content, doc.data, doc.url)
        end
      end
    end

    # ---------- 其它 collection（教程等）：整篇克隆 ----------
    def localize_other_docs
      @site.collections.each do |name, coll|
        next if WALLPAPER_COLLECTIONS.include?(name)
        next if name == "posts"

        coll.docs.each do |doc|
          next unless doc.data["layout"].to_s == "tutorial"
          clone_object(doc, doc.content, doc.data, doc.url)
        end
      end
    end

    # ---------- 静态页面：首页 / 关于 / 应用 / 标签 / 标签页 ----------
    def localize_pages
      @site.pages.dup.each do |page|
        next unless localizable_page?(page)
        clone_object(page, page.content, page.data, page.url)
      end
    end

    def localizable_page?(page)
      url = page.url.to_s
      return false if @prefixes.any? { |p| url == p || url.start_with?("#{p}/") }
      return true if STATIC_URLS.include?(url)
      url.start_with?("/tag/")
    end

    # 为对象标记默认语言并克隆出其它语言版本。
    def clone_object(obj, content, data, url)
      alternates = build_alternates(url)
      mark_default(obj, url, alternates)

      @others.each do |lang|
        d = data.dup
        d["lang"]       = lang["code"]
        d["lang_prefix"] = lang["prefix"]
        d["html_lang"]  = lang["html_lang"]
        d["permalink"]  = "#{lang["prefix"]}#{url}"
        d["alternates"] = alternates
        # 首页（/）的浏览器/SEO 标题、描述、关键词按语言本地化，取自 i18n home.*
        apply_home_seo(d, lang["code"]) if url == "/"
        @site.pages << MultilangPage.new(@site, content, d)
      end
    end

    def mark_default(obj, url, alternates)
      obj.data["lang"]        = @default["code"]
      obj.data["lang_prefix"] = ""
      obj.data["html_lang"]   = @default["html_lang"]
      obj.data["alternates"]  = alternates
      # 默认（英语）首页的 SEO 字段同样按 i18n home.* 本地化，保持与克隆页一致
      apply_home_seo(obj.data, @default["code"]) if url == "/"
    end

    # 为首页 data 写入本地化 SEO 字段（title / description / keyword），取自 i18n home.*；
    # 缺 key 时不覆盖（保留原有值）。
    def apply_home_seo(data, lang_code)
      home = (@i18n[lang_code] || {})["home"] || {}
      data["title"]       = home["title"] if home["title"]
      data["description"] = home["description"] if home["description"]
      data["keyword"]     = home["keywords"] if home["keywords"]
      data["is_home"]     = true
    end

    # 首页（/）在指定语言下的浏览器/SEO 标题，取自 i18n home.title；
    # 无该 key 时返回 nil（回退 site.title）。
    def home_title(lang_code)
      (@i18n[lang_code] || {})["home"]&.fetch("title", nil)
    end

    def build_alternates(url)
      @langs.map do |l|
        {
          "code"     => l["code"],
          "hreflang" => l["hreflang"],
          "name"     => l["name"],
          "url"      => "#{l["prefix"]}#{url}",
        }
      end
    end

    # 取某语言的文章正文；返回 [正文, 是否为缺译占位]
    def section_for(lang, sections, default_body)
      marker = lang["marker"].to_s
      # 优先按 marker（如 en/sc/tc/jp/in/ko）匹配正文片段
      return [sections[marker], false] if !marker.empty? && sections.key?(marker)
      # 兼容旧文章：源站曾以语言代码（如 ko）而非 marker 标记片段，
      # marker 非空但 sections 中只有代码键时仍能找到对应片段
      return [sections[lang["code"].to_s], false] if sections.key?(lang["code"].to_s)
      # 源站完全没有该语言内容（marker 为空）：输出占位提示
      return [placeholder_body(lang), true] if marker.empty?
      # 个别文章缺少该语言片段：回退英语正文并标记
      [default_body, true]
    end

    def placeholder_body(lang)
      note = (@i18n[lang["code"]] || {})["translation_pending"]
      note ||= "Content is not yet available in this language."
      %(<p class="translation-pending">#{note}</p>\n)
    end

    # 从某语言正文 markdown 中提取标题：取第一个一级/二级小标题行（# 或 ##）的文字。
    # 各语言段落标题形如 "# No.20251216 我獨自升級 程肖宇 動態壁紙"，去掉井号与前置空格即为该语言标题。
    # 若正文无小标题（如缺译占位 / 回退英语正文），返回 nil，由调用方回退 frontmatter 标题。
    def extract_title(body)
      line = body.to_s.lines.find { |l| HEADING_RE.match?(l.lstrip) }
      return nil unless line
      line.strip.sub(/\A\#{1,2}\s*/, "").strip
    end

    # 构建 {语言代码 => 该语言标题} 映射，供首页各语言网格展示本地化标题。
    # 默认（英语）用 frontmatter 标题；其它语言取自各自正文小标题，缺译的回退英语。
    def localized_titles(sections, default_body)
      titles = {}
      titles[@default["code"].to_s] = extract_title(sections[@default["marker"].to_s] || sections.values.first)
      @others.each do |lang|
        body, missing = section_for(lang, sections, default_body)
        next if body.nil?
        titles[lang["code"].to_s] = missing ? titles[@default["code"].to_s] : extract_title(body)
      end
      titles
    end

    # ---------- 文章按标记拆分 ----------
    # 返回 Hash{marker_code => 该语言的完整 markdown（正文 + 行动号召 include + 话题标签）}
    def split_sections(content)
      matches = []
      content.scan(MARKER_RE) { matches << Regexp.last_match }
      return {} if matches.empty?

      segs = []
      prev_end = 0
      matches.each do |m|
        segs << [content[prev_end...m.begin(0)], m[1], m[0]]
        prev_end = m.end(0)
      end
      trailing = content[prev_end..] || ""

      # 每个分隔段的 tags 部分（位于下一个段落的开头，或整篇末尾）
      tags_parts = segs.map { |seg, _c, _m| split_segment(seg)[0] }
      trailing_tags = split_segment(trailing)[0]

      sections = {}
      segs.each_with_index do |(seg, code, marker), i|
        body = split_segment(seg)[1].to_s.strip
        tags = (i + 1 < segs.length ? tags_parts[i + 1] : trailing_tags).to_s.strip

        # 保留 markdown 源码（含 {% include %} 等 liquid 标签），不在此处提前渲染。
        # 由 MultilangPage 的 converter 覆盖在 Jekyll 渲染管道中执行
        # markdown → HTML 转换，与默认 page 渲染顺序一致（先 liquid 后 converter）。
        piece = body.dup
        piece << "\n\n#{marker}"
        piece << "\n\n#{tags}" unless tags.empty?
        sections[code] = "#{piece.strip}\n"
      end
      sections
    end

    # 把一段文本拆成 [话题标签行部分, 正文部分]：
    # 正文从第一个以 "# "（井号加空格）开头的小标题行开始。
    def split_segment(text)
      lines = text.to_s.lines
      idx = lines.index { |line| HEADING_RE.match?(line.lstrip) }
      return [text.to_s, ""] if idx.nil?
      [lines[0...idx].join, lines[idx..].join]
    end
  end
end
