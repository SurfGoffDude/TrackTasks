import Foundation
import Testing
@testable import TrackTasksCore

struct FilesActionTests {
    private let nasty = ["мой отчёт.pdf", "a \"b\" 'c'.pdf", "две\nстроки\r.pdf", "x\u{2028}y\u{85}z.pdf", "back\\slash.pdf", "sub/план.txt"]

    private func decoded(_ line: String) throws -> String {
        try JSONDecoder().decode(String.self, from: Data(line.utf8))
    }

    @Test(arguments: FilesAction.allCases) func promptHasPathsAndRules(_ action: FilesAction) throws {
        let p = action.prompt(folder: "/tmp/Мои \"папки\"\n", selection: nasty, date: "2026-11-25")
        // Every name is on its own line and reads back unchanged.
        let listed = try p.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("- \"") }.map { try decoded(String($0.dropFirst(2))) }
        #expect(listed == nasty)
        let folder = try #require(p.split(whereSeparator: \.isNewline).first { $0.hasPrefix("Папка: ") })
        #expect(try decoded(String(folder.dropFirst("Папка: ".count))) == "/tmp/Мои \"папки\"\n")
        for s in ["«Результаты/»", "2026-11-25", "не перезаписывай", "исходные файлы не меняй"] { #expect(p.contains(s), "\(s)") }
        #expect(p.contains("скриптом чтения") == (action != .letter))
    }

    @Test(arguments: FilesAction.allCases) func withoutSelectionWholeFolder(_ action: FilesAction) {
        let p = action.prompt(folder: "/tmp/a", selection: [], date: "2026-11-25")
        #expect(p.contains("вся папка") && p.contains("\"/tmp/a\"") && !p.contains("только эти файлы"))
    }

    @Test func presentationForm() {
        func p(_ f: FilesAction.Presentation) -> String {
            FilesAction.presentation.prompt(folder: "/a", selection: [], date: "2026-11-25", presentation: f)
        }
        let full = p(.init(audience: " совет\nдиректоров ", slides: 12, template: "мой \"шаблон\".pptx"))
        for s in ["Аудитория: \"совет\\nдиректоров\"", "Число слайдов: 12", "Шаблон: \"мой \\\"шаблон\\\".pptx\"", "только после моего согласия"] {
            #expect(full.contains(s), "\(s)")
        }
        let empty = p(.init(slides: 0))
        #expect(empty.contains("Аудитория не указана") && empty.contains("Число слайдов: 3") && !empty.contains("Шаблон:"))
        #expect(p(.init(slides: 999)).contains("Число слайдов: 40"))
    }

    @Test(arguments: FilesAction.allCases) func withOffice(_ action: FilesAction) {
        #expect(action.availability(selection: [], officeReady: true) == .available)
        #expect(action.availability(selection: ["a.docx", "b.xlsx"], officeReady: true) == .available)
    }

    @Test(arguments: FilesAction.allCases) func withoutOffice(_ action: FilesAction) {
        func needs(_ selection: [String]) -> Bool {
            if case .needsOffice = action.availability(selection: selection, officeReady: false) { return true }
            return false
        }
        let creates: Set<FilesAction> = [.table, .presentation, .report, .extract]
        #expect(needs([]) == creates.contains(action))
        #expect(needs(["a.pdf", "b.csv"]) == creates.contains(action))
        #expect(needs(["a.pdf", "b.DOCX"]))
    }

    @Test(arguments: [true, false]) func compareNeedsTwo(_ officeReady: Bool) {
        guard case .unavailable = FilesAction.compare.availability(selection: ["a.docx"], officeReady: officeReady) else {
            Issue.record("one file must not be comparable"); return
        }
        #expect(FilesAction.compare.availability(selection: ["a.pdf", "b.pdf"], officeReady: officeReady) == .available)
    }
}
