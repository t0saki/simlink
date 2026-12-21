import Foundation

/// 紧急号码判断（包内唯一的一张表，去电前的提示也用它）。
/// 经网关拨紧急号码不一定合适（电话从模块所在地拨出，手机到网关的链路可能高延迟或丢包），但这只是提示，用户坚持就照拨，见 docs/api.md 6.3。
/// 改这张表或判定规则时同步改 mock-gateway 的 `EMERGENCY` / `is_emergency` 和 docs/api.md 6.3。
public enum EmergencyNumbers {
    /// 经网关拨出时接到哪里，决定给用户的说明怎么写。
    public enum Kind: Hashable, Sendable {
        /// 模块所在地编号计划里的紧急号码：从模块拨出，接到模块所在城市的紧急服务。
        case domestic
        /// 其他编号计划的紧急号码 / 国际通用号码：经网关（模块里的卡）多半打不通，或接到模块所在地的服务。
        case foreign
    }

    /// 模块所在地的编号计划：110 报警、119 火警、120 急救、122 交通事故、12110 短信报警、12395 水上遇险、12119 森林火警。
    public static let domestic: Set<String> = ["110", "119", "120", "122", "12110", "12395", "12119"]
    /// 其他编号计划 / 国际通用：999、995（部分国家和地区的报警、急救/消防），112（GSM 通用），911。
    public static let foreign: Set<String> = ["999", "995", "112", "911"]
    public static let numbers: Set<String> = domestic.union(foreign)

    /// 按该编号计划，手机拨"区号 + 这几个号"会接到对应城市的紧急中心，所以带区号的写法也算。
    static let areaDialable: Set<String> = ["110", "119", "120", "122"]

    /// 是哪一类紧急号码；不是返回 nil。
    public static func kind(_ number: String) -> Kind? {
        guard let bare = canonical(number) else { return nil }
        return domestic.contains(bare) ? .domestic : .foreign
    }

    /// 判定（docs/api.md 6.3）：折半角、去分隔符、去 `+86`/`0086` 之后，
    /// 整串命中表；或"长途冠字 0 + 区号（10、2x 或 3–9 开头的三位）+ 110/119/120/122"；或 `+86` 后"区号 + 这四个号"。
    public static func isEmergency(_ number: String) -> Bool {
        canonical(number) != nil
    }

    /// 交给系统电话拨的裸紧急号码（`+86 120` → `120`，`021-110` → `110`）；不是紧急号码返回 nil。
    /// 带国家码或区号的写法在别的网络里拨不到急救中心，系统也不会按紧急呼叫处理，所以必须剥掉。
    public static func canonical(_ number: String) -> String? {
        let (s, hadCountryCode) = normalize(number)
        if numbers.contains(s) { return s }
        if s.hasPrefix("0"), endsWithAreaCodePlusEmergency(s.dropFirst()) { return String(s.suffix(3)) }
        if hadCountryCode, endsWithAreaCodePlusEmergency(Substring(s)) { return String(s.suffix(3)) }
        return nil
    }

    /// `s` 是否恰好为"区号 + 110/119/120/122"。区号按该编号计划：两位的是 `10`、`2x`，三位的以 3–9 开头。
    private static func endsWithAreaCodePlusEmergency(_ s: Substring) -> Bool {
        guard s.allSatisfy({ $0.isASCII && $0.isNumber }), areaDialable.contains(String(s.suffix(3))) else {
            return false
        }
        switch s.count {
        case 5: return s.hasPrefix("10") || s.hasPrefix("2")
        case 6: return s.first.map { ("3"..."9").contains($0) } ?? false
        default: return false
        }
    }

    /// 折半角，去掉空白、连字符、括号、点，再去掉 `+86` / `0086` 国家码前缀。
    static func normalize(_ raw: String) -> (digits: String, hadCountryCode: Bool) {
        let folded = PeerInput.foldFullwidth(raw)
        var s = String(folded.unicodeScalars.filter { !" \t\n-().\u{00A0}\u{3000}".unicodeScalars.contains($0) })
        if s.hasPrefix("+86") {
            s.removeFirst(3)
            return (s, true)
        } else if s.hasPrefix("0086") {
            s.removeFirst(4)
            return (s, true)
        }
        return (s, false)
    }
}
