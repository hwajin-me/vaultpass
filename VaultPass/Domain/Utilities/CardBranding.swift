import Foundation

/// What a payment card's icon can show when the user set none: the issuer, found in the item's
/// name, and the network, found in the number. Cards have no website, so without this every
/// card in the list looked the same.
///
/// Privacy: only a host from the fixed list below can reach the icon service (through
/// `FaviconLoader` and its rules). The card's name, number and brand never leave the device.
nonisolated enum CardBranding {

    /// Issuer names as they appear at the start of a word, with the host of the issuer's site.
    /// Longer names come before names they contain ("kakaopay" before "kakao").
    private static let issuers: [(names: [String], host: String)] = [
        (["hyundaicard", "hyundai card", "현대카드"], "hyundaicard.com"),
        (["samsungcard", "samsung card", "삼성카드"], "samsungcard.com"),
        (["shinhancard", "shinhan", "신한"], "shinhancard.com"),
        (["kbcard", "kb card", "kb kookmin", "kookmin", "kb국민", "국민카드"], "kbcard.com"),
        (["lottecard", "lotte card", "롯데카드"], "lottecard.co.kr"),
        (["hanacard", "hana card", "하나카드"], "hanacard.co.kr"),
        (["wooricard", "woori", "우리카드"], "wooricard.com"),
        (["bccard", "bc card", "비씨카드", "bc카드"], "bccard.com"),
        (["nhcard", "nh card", "nonghyup", "농협", "nh농협"], "nonghyup.com"),
        (["kakaobank", "카카오뱅크"], "kakaobank.com"),
        (["kakaopay", "카카오페이"], "kakaopay.com"),
        (["kbank", "k bank", "케이뱅크"], "kbanknow.com"),
        (["tossbank", "toss", "토스"], "toss.im"),
        (["naverpay", "네이버페이"], "pay.naver.com"),
        (["travel wallet", "travelwallet", "트래블월렛"], "travel-wallet.com"),
        (["okx"], "okx.com"),
        (["revolut"], "revolut.com"),
        (["wise"], "wise.com"),
        (["monzo"], "monzo.com"),
        (["n26"], "n26.com"),
        (["american express", "amex"], "americanexpress.com"),
        (["capital one"], "capitalone.com"),
        (["chase"], "chase.com"),
        (["citibank", "citi"], "citi.com"),
        (["bank of america"], "bankofamerica.com"),
        (["wells fargo"], "wellsfargo.com"),
        (["hsbc"], "hsbc.com"),
        (["barclaycard", "barclays"], "barclays.co.uk"),
    ]

    /// The issuer's host when the name starts with, or contains as whole words, a known issuer.
    static func issuerHost(cardName: String) -> String? {
        let name = cardName.lowercased()
        for issuer in issuers where issuer.names.contains(where: { contains($0, in: name) }) {
            return issuer.host
        }
        return nil
    }

    /// Latin names must end at a word boundary ("Wiseman" is not Wise); Korean ones may run on
    /// ("신한체크"), as compounds are written without spaces.
    private static func contains(_ issuer: String, in name: String) -> Bool {
        var start = name.startIndex
        while let range = name.range(of: issuer, range: start..<name.endIndex) {
            let before = range.lowerBound == name.startIndex ? nil : name[name.index(before: range.lowerBound)]
            let after = range.upperBound == name.endIndex ? nil : name[range.upperBound]
            let isLatin = issuer.unicodeScalars.allSatisfy(\.isASCII)
            let startsWord = before.map { !$0.isLetter && !$0.isNumber } ?? true
            let endsWord = after.map { !isLatin || !$0.isASCII || (!$0.isLetter && !$0.isNumber) } ?? true
            if startsWord, endsWord { return true }
            start = range.upperBound
        }
        return false
    }

    /// The card network by its number range (ISO/IEC 7812 issuer identification numbers).
    static func brand(number: String?) -> String? {
        let digits = (number ?? "").filter(\.isWholeNumber)
        guard digits.count >= 12, let two = Int(digits.prefix(2)), let four = Int(digits.prefix(4)) else { return nil }
        switch two {
        case 40...49: return "Visa"
        case 51...55: return "Mastercard"
        case 34, 37: return "Amex"
        case 35 where (3528...3589).contains(four): return "JCB"
        case 36, 38, 39: return "Diners"
        case 62: return "UnionPay"
        case 65: return "Discover"
        default:
            if (2221...2720).contains(four) { return "Mastercard" }
            if four == 6011 { return "Discover" }
            return nil
        }
    }
}
