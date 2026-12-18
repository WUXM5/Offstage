import Foundation

/// 界面和报错的语言跟系统走：中文系统用中文，其余用英文。
/// 先按系统给应用挑语言的规则在 en、zh-Hans（Info.plist 里声明的两种，Sparkle 的窗口也按它挑）里选；
/// 繁体中文系统按那套规则会落到英文，这里也给中文。
/// forPreferences 传 nil 是「按当前用户的语言设置」；不带这个参数的版本只看主程序包里有哪些语言，命令行里永远得到 en（2026-12-06 实测）。
public enum Lang {
    public static let zh = Bundle.preferredLocalizations(from: ["en", "zh-Hans"], forPreferences: nil).first == "zh-Hans"
        || Locale.preferredLanguages.first?.hasPrefix("zh") == true
}

public func L(_ zh: String, _ en: String) -> String { Lang.zh ? zh : en }
