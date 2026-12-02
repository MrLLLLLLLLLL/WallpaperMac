import Foundation

public enum WorkshopBrowseLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case simplifiedChinese
    case english

    public var id: String { rawValue }

    public var settingsTitle: String {
        switch self {
        case .system: return "跟随系统"
        case .simplifiedChinese: return "简体中文"
        case .english: return "English"
        }
    }

    public func resolved(using locale: Locale = .current) -> WorkshopBrowseLanguage {
        guard self == .system else { return self }
        let identifier = locale.identifier
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
        return identifier.hasPrefix("zh") ? .simplifiedChinese : .english
    }

    public func localizedTagTitle(_ tag: String, using locale: Locale = .current) -> String {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard resolved(using: locale) == .simplifiedChinese else { return trimmed }
        if let match = trimmed.range(of: #"^(\d{3,5})\s*[x×]\s*(\d{3,5})$"#, options: .regularExpression) {
            let dimensions = String(trimmed[match])
                .replacingOccurrences(of: "×", with: "x")
                .split(separator: "x")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if dimensions.count == 2 { return "\(dimensions[0]) × \(dimensions[1])" }
        }
        return Self.simplifiedChineseTagNames[trimmed.lowercased()] ?? trimmed
    }

    public func tagGroupTitle(_ group: WorkshopTagGroup, using locale: Locale = .current) -> String {
        let chinese = resolved(using: locale) == .simplifiedChinese
        switch (group, chinese) {
        case (.subject, true): return "题材"
        case (.subject, false): return "Subject"
        case (.styleAndMood, true): return "风格与氛围"
        case (.styleAndMood, false): return "Style & mood"
        case (.visualAndProduction, true): return "视觉与制作方式"
        case (.visualAndProduction, false): return "Visual & production"
        case (.scenesAndSeasons, true): return "场景与季节"
        case (.scenesAndSeasons, false): return "Scenes & seasons"
        case (.interactionAndPlayback, true): return "互动与播放"
        case (.interactionAndPlayback, false): return "Interaction & playback"
        case (.other, true): return "其他标签"
        case (.other, false): return "Other tags"
        }
    }

    public func resolutionGroupTitle(_ group: WorkshopResolutionGroup, using locale: Locale = .current) -> String {
        let chinese = resolved(using: locale) == .simplifiedChinese
        switch (group, chinese) {
        case (.standardDefinition, true): return "标清"
        case (.standardDefinition, false): return "Standard definition"
        case (.portrait, true): return "纵向"
        case (.portrait, false): return "Portrait"
        case (.ultrawide, true): return "超宽"
        case (.ultrawide, false): return "Ultrawide"
        case (.dualMonitor, true): return "双显示器"
        case (.dualMonitor, false): return "Dual monitor"
        case (.tripleMonitor, true): return "三显示器"
        case (.tripleMonitor, false): return "Triple monitor"
        case (.portraitMonitor, true): return "纵向监视器"
        case (.portraitMonitor, false): return "Portrait monitor"
        case (.exactDimensions, true): return "具体分辨率"
        case (.exactDimensions, false): return "Exact dimensions"
        case (.other, true): return "其他分辨率"
        case (.other, false): return "Other resolution"
        }
    }

    public func kindTitle(_ kind: WorkshopKind, unsupported: String, using locale: Locale = .current) -> String {
        let chinese = resolved(using: locale) == .simplifiedChinese
        switch (kind, chinese) {
        case (.video, true): return "视频"
        case (.video, false): return "Video"
        case (.web, true): return "网页"
        case (.web, false): return "Web"
        case (.scene, true): return "场景（\(unsupported)）"
        case (.scene, false): return "Scene (\(unsupported))"
        case (.application, true): return "应用（\(unsupported)）"
        case (.application, false): return "Application (\(unsupported))"
        case (.unknown, true): return "其他"
        case (.unknown, false): return "Other"
        }
    }

    public func ageRatingTitle(_ rating: WorkshopAgeRating, using locale: Locale = .current) -> String {
        let chinese = resolved(using: locale) == .simplifiedChinese
        switch (rating, chinese) {
        case (.everyone, true): return "大众级"
        case (.everyone, false): return "Everyone"
        case (.questionable, true): return "家长指导级"
        case (.questionable, false): return "Parental guidance"
        case (.mature, true): return "限制级"
        case (.mature, false): return "Restricted"
        }
    }

    public func sortTitle(_ sort: WorkshopBrowseSort, using locale: Locale = .current) -> String {
        let chinese = resolved(using: locale) == .simplifiedChinese
        switch (sort, chinese) {
        case (.trending, true): return "热门趋势"
        case (.trending, false): return "Trending"
        case (.topRated, true): return "好评最多"
        case (.topRated, false): return "Top rated"
        case (.mostSubscribed, true): return "订阅最多"
        case (.mostSubscribed, false): return "Most subscribed"
        case (.newest, true): return "最新发布"
        case (.newest, false): return "Recently published"
        case (.recentlyUpdated, true): return "最近更新"
        case (.recentlyUpdated, false): return "Recently updated"
        }
    }

    private static let simplifiedChineseTagNames: [String: String] = [
        "abstract": "抽象",
        "anime": "动漫",
        "animal": "动物",
        "animals": "动物",
        "architecture": "建筑",
        "audio responsive": "音频响应",
        "artwork": "艺术作品",
        "boys": "男性",
        "car": "汽车",
        "cars": "汽车",
        "cartoon": "卡通",
        "city": "城市",
        "christmas": "圣诞节",
        "cgi": "CGI",
        "cyberpunk": "网络朋克",
        "cute": "可爱",
        "customizable": "可自定义",
        "dark": "暗色",
        "application": "应用",
        "dynamic resolution": "动态分辨率",
        "everyone": "大众级",
        "mature": "限制级",
        "other resolution": "其他分辨率",
        "questionable": "家长指导级",
        "scene": "场景",
        "dual monitor": "双显示器",
        "dual monitors": "双显示器",
        "dual screen": "双显示器",
        "fantasy": "奇幻",
        "female": "女性",
        "females": "女性",
        "fireworks": "烟花",
        "game": "游戏",
        "games": "游戏",
        "girls": "女性",
        "male": "男性",
        "males": "男性",
        "halloween": "万圣节",
        "illustration": "插画",
        "interactive": "交互式",
        "internet things": "网络事物",
        "landscape": "风景",
        "light": "明亮",
        "looping": "循环",
        "medieval": "中世纪",
        "minimalist": "极简",
        "mmd": "MMD",
        "movie": "电影",
        "music": "音乐",
        "nature": "自然",
        "neon": "霓虹",
        "network things": "网络事物",
        "not specified style": "未制定样式",
        "no style": "未制定样式",
        "original": "原创",
        "pixel art": "像素艺术",
        "portrait": "纵向",
        "portrait monitor": "纵向监视器",
        "preset": "预设",
        "rain": "雨",
        "relaxing": "舒缓",
        "relax": "放松",
        "retro": "复古",
        "sci fi": "科幻",
        "sd": "标清",
        "standard definition": "标清",
        "standard resolution": "标清",
        "480p": "标清",
        "576p": "标清",
        "sci-fi": "科幻",
        "science fiction": "科幻",
        "seasonal": "季节",
        "space": "太空",
        "spring": "春季",
        "summer": "夏季",
        "technology": "科技",
        "sports": "运动",
        "triple monitor": "三显示器",
        "triple monitors": "三显示器",
        "triple screen": "三显示器",
        "ultrawide": "超宽",
        "ultra wide": "超宽",
        "vertical": "纵向",
        "vertical monitor": "纵向监视器",
        "tv show": "电视节目",
        "vehicle": "汽车",
        "video": "视频",
        "wallpaper": "壁纸",
        "web": "网页",
        "winter": "冬季",
        "autumn": "秋季",
        "fall": "秋季"
    ]
}
