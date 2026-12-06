import Testing
@testable import HedyKit

@Suite struct PhoneNumberTests {
    let jp = "81"

    /// One number, however it was written, is one identity and reads the same.
    @Test func formsOfOneNumberAgree() {
        let forms = ["07012345678", "070-1234-5678", "070 1234 5678", "+817012345678", "+81 70-1234-5678",
                     "(+81) 070-1234-5678", "010 81 70 1234 5678"]
        for f in forms {
            let n = PhoneNumber(f, home: jp)
            #expect(n.canonical == "+817012345678", "\(f)")
            #expect(n.display(home: jp) == "070 1234 5678", "\(f)")
            #expect(n.dialString(home: jp) == "07012345678", "\(f)")
            #expect(n.systemHandle(home: jp) == "070 1234 5678", "\(f)")
        }
    }

    /// Japanese groups follow the numbering plan (libphonenumber).
    @Test func japaneseGrouping() {
        let cases = [
            ("09012345678", "090 1234 5678"),   // mobile 3-4-4
            ("08012345678", "080 1234 5678"),
            ("05012345678", "050 1234 5678"),   // IP phone
            ("0312345678", "03 1234 5678"),     // Tokyo 2-4-4
            ("0612345678", "06 1234 5678"),     // Osaka
            ("0451234567", "045 123 4567"),     // Yokohama 3-3-4
            ("0466123456", "0466 12 3456"),     // Fujisawa 4-2-4
            ("0126712345", "01267 1 2345"),     // 5-1-4
            ("0120123456", "0120 123 456"),     // toll free
            ("0570123456", "0570 123 456"),     // navi dial
            ("08001234567", "0800 123 4567"),
        ]
        for (raw, want) in cases {
            #expect(PhoneNumber(raw, home: jp).display(home: jp) == want, "\(raw)")
            #expect(PhoneNumber(raw, home: jp).dialString(home: jp) == raw, "\(raw)")
        }
    }

    /// Only numbers abroad carry a country code.
    @Test func internationalNumbers() {
        let us = PhoneNumber("+1 212 555 0100", home: jp)
        #expect(us.display(home: jp) == "(+1) 212 555 0100")
        #expect(us.dialString(home: jp) == "+12125550100")
        #expect(us.systemHandle(home: jp) == "+12125550100")
        #expect(PhoneNumber("010 1 212 555 0100", home: jp).canonical == "+12125550100")
        let cn = PhoneNumber("+8613800138000", home: jp)
        #expect(cn.display(home: jp) == "(+86) 138 0013 8000")
        // A Japanese number seen from another home country.
        #expect(PhoneNumber("+817012345678", home: "1").display(home: "1") == "(+81) 70 1234 5678")
    }

    /// Short and service codes are kept as typed.
    @Test func shortCodes() {
        for code in ["110", "117", "188", "#31#", "*67", "600"] {
            let n = PhoneNumber(code, home: jp)
            #expect(n.countryCode == nil && n.canonical == code)
            #expect(n.display(home: jp) == code && n.dialString(home: jp) == code)
        }
    }
}
