import Darwin
import Foundation

// Builds the ordered connection-candidate list — best-first: LAN, then tailnet,
// then the public tunnel URL. The phone walks this list and direct-connects to
// the first reachable bridge; nothing relays the traffic on the first two.
//
// 兩個消費者:配對 QR 的 `hosts=`(出貨路徑)與 CloudKit 的
// `Device.hostCandidates`(kernel build 關著)。
//
// ⚠️ **順序是 LAN 先、tailnet 後**(2026-10-11 修正,原本相反)。理由:tailnet
// 候選要**手機自己開著 Tailscale** 才通,LAN 不用;兩個都通的情境(在家 + 手機
// 有 Tailscale)LAN 直連更快,不必多繞一層 WireGuard。這也讓順序與
// `pocket-pair.py:candidate_hosts()` 對齊 —— 同一份名單由兩支程式產生,排序
// 不一致會讓「為什麼這支手機選了另一條路」變成查不出來的問題。
public enum HostCandidates {
    /// 所有安裝共用的後備網域(維護者的機器)。
    ///
    /// 它只該出現在「還沒有自己的網址」的過渡期 UI 裡,**絕不可以**被當成
    /// 使用者自己的位址寫進任何候選清單、QR、或雲端註冊(工單 #98,2026-12-27
    /// 機主拍板:prod 不綁個人裝置)。`Config.sharedFallbackHost` 引用這裡 ——
    /// 這是唯一的正本,`SharedFallbackHostTests` 守著它。
    public static let sharedFallbackHost = "connect.pocketone.app"

    /// true = 這個 URL 指向共用後備網域(比對 URL host,不是整串子字串 ——
    /// 免得誤殺像 `connect.pocketone.app.evil.example` 或路徑裡剛好帶字樣的網址)。
    public static func isSharedFallback(_ urlString: String?) -> Bool {
        guard let urlString, let host = URL(string: urlString)?.host else { return false }
        return host == sharedFallbackHost
    }

    /// - Parameters:
    ///   - bridgePort: local bridge port (candidates point straight at it).
    ///   - tunnelURL: public tunnel base URL from Config.connectURL, appended last.
    ///     指向共用後備網域時**整個略過**:那不是這台機器的位址,寫進去會讓
    ///     手機拿自己的 token 去敲別人的 bridge(與 QR 守門同一條不變量)。
    public static func gather(bridgePort: Int, tunnelURL: String?) -> [String] {
        var tailnet: [String] = []
        var lan: [String] = []
        for ip in localIPv4Addresses() {
            if isTailnetIP(ip) {
                tailnet.append("http://\(ip):\(bridgePort)")
            } else if isPrivateIP(ip) {
                lan.append("http://\(ip):\(bridgePort)")
            }
        }
        var out = lan + tailnet
        if let tunnelURL, !tunnelURL.isEmpty, !isSharedFallback(tunnelURL) {
            out.append(tunnelURL)
        }
        return out
    }

    /// Tailscale assigns addresses from the CGNAT range 100.64.0.0/10.
    static func isTailnetIP(_ ip: String) -> Bool {
        guard let o = octets(ip) else { return false }
        return o[0] == 100 && (64...127).contains(o[1])
    }

    /// RFC1918 private ranges → LAN candidates.
    static func isPrivateIP(_ ip: String) -> Bool {
        guard let o = octets(ip) else { return false }
        if o[0] == 10 { return true }
        if o[0] == 172, (16...31).contains(o[1]) { return true }
        if o[0] == 192, o[1] == 168 { return true }
        return false
    }

    private static func octets(_ ip: String) -> [Int]? {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return nil }
        return parts
    }

    /// 本機 up 且非 loopback 的 IPv4(含 tailnet 的 100.64/10)。
    /// public:引導精靈的「③ 對外通道」要拿這份原始資料去組 ReachabilityReport。
    public static func localIPv4Addresses() -> [String] {
        var addrs: [String] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return addrs }
        defer { freeifaddrs(head) }
        var ptr = head
        while let ifa = ptr?.pointee {
            defer { ptr = ifa.ifa_next }
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let flags = Int32(ifa.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            var sin = sockaddr_in()
            memcpy(&sin, sa, MemoryLayout<sockaddr_in>.size)
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var inAddr = sin.sin_addr
            if inet_ntop(AF_INET, &inAddr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                addrs.append(String(cString: buf))
            }
        }
        return addrs
    }
}
