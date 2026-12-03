import Foundation
import Testing
@testable import PaseoKit

struct ZeroSubUsageTests {
    @Test func decodesUsageWindowsAndSelectedAccount() throws {
        let output = try JSONValue.parse("""
        {
          "accounts": [
            {"id":"one","family":"claude","label":"Personal","status":"limited","usage":{
              "windows":[
                {"id":"five_hour","label":"5-hour","usedPercent":100,"resetsAt":"2026-12-04T09:00:00Z"},
                {"id":"seven_day","label":"Weekly","usedPercent":42.5,"resetsAt":null}
              ]
            }},
            {"id":"two","family":"codex","label":"Backup","status":"disabled","usage":null}
          ],
          "currentAccountId":"one"
        }
        """)
        let usage = try #require(ZeroSubUsage(output))
        #expect(usage.currentAccountId == "one")
        #expect(usage.accounts.map(\.provider) == [.claude, .codex])
        #expect(usage.accounts.map(\.status) == [.limited, .disabled])
        #expect(usage.accounts.map(\.label) == ["Personal", "Backup"])
        #expect(usage.accounts[0].windows.map(\.usedPercent) == [100, 42.5])
        #expect(usage.accounts[0].windows[0].resetsAt == Date(timeIntervalSince1970: 1_796_374_800))
        #expect(usage.accounts[0].windows[1].resetsAt == nil)
        #expect(usage.accounts[1].windows.isEmpty)
    }

    @Test func rejectsFullStateAndOmitsUnsafeLabels() throws {
        let state = try JSONValue.parse("""
        {"accounts":[{"id":"one","family":"claude","label":"Personal","status":"ready","home":"/example"}]}
        """)
        #expect(ZeroSubUsage(state) == nil)

        let projection = try JSONValue.parse("""
        {"accounts":[{"id":"one","family":"claude","label":"fake@example.invalid","status":"ready","usage":null}],
         "currentAccountId":"missing"}
        """)
        let usage = try #require(ZeroSubUsage(projection))
        #expect(usage.accounts.first?.label == nil)
        #expect(usage.currentAccountId == nil)
    }
}
