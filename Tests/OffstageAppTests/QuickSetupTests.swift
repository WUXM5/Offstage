import AppKit
import Testing
@testable import OffstageApp

struct QuickSetupTests {
    @Test func onlySelectedSkillsAreInstalledAndOrdinaryFilesArePreserved() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:root) }
        let link = root.appendingPathComponent("bin/offstage")
        let tool = URL(fileURLWithPath:"/usr/bin/true")
        let a = root.appendingPathComponent("a/SKILL.md")
        let b = root.appendingPathComponent("b/SKILL.md")
        try Installer.writeTools(link:link,executable:tool,skills:[],text:nil)
        #expect(try fm.destinationOfSymbolicLink(atPath:link.path) == tool.path)
        #expect(!fm.fileExists(atPath:a.path))
        try Installer.writeTools(link:link,executable:tool,skills:[a],text:"skill")
        #expect(try String(contentsOf:a,encoding:.utf8) == "skill")
        #expect(!fm.fileExists(atPath:b.path))
        try Installer.writeTools(link:link,executable:tool,skills:[a,b],text:"updated")
        #expect(try Data(contentsOf:a) == Data(contentsOf:b))
        try fm.removeItem(at:link)
        try Data("keep".utf8).write(to:link)
        #expect(throws: (any Error).self) {
            try Installer.writeTools(link:link,executable:tool,skills:[a,b],text:"new")
        }
        #expect(try String(contentsOf:link,encoding:.utf8) == "keep")
        #expect(try String(contentsOf:a,encoding:.utf8) == "updated")
    }

    @Test func removingASkillLeavesOtherFilesAndLinksAlone() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:root) }
        let skill = root.appendingPathComponent("a/offstage/SKILL.md"), folder = skill.deletingLastPathComponent()
        func write() throws {
            try fm.createDirectory(at:folder,withIntermediateDirectories:true)
            try Data("skill".utf8).write(to:skill)
        }
        try write()
        try Installer.removeSkill(skill)
        #expect(!fm.fileExists(atPath:folder.path))
        try write()
        let note = folder.appendingPathComponent("mine.md")
        try Data("mine".utf8).write(to:note)
        try Installer.removeSkill(skill)
        #expect(!fm.fileExists(atPath:skill.path) && fm.fileExists(atPath:note.path))
        // 目录是链接：两头都不动
        try write()
        let link = root.appendingPathComponent("b/offstage")
        try fm.createDirectory(at:link.deletingLastPathComponent(),withIntermediateDirectories:true)
        try fm.createSymbolicLink(at:link,withDestinationURL:folder)
        #expect(throws: (any Error).self) { try Installer.removeSkill(link.appendingPathComponent("SKILL.md")) }
        #expect(fm.fileExists(atPath:skill.path) && fm.fileExists(atPath:link.path))
    }

    @Test func renamedSkillReplacesTheOldFolderOnce() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:root) }
        let old = root.appendingPathComponent("a/offstage/SKILL.md")
        let new = root.appendingPathComponent("a/\(Installer.skill)/SKILL.md")
        // 没装过：什么都不建
        try Installer.moveSkill(from:old,to:new,text:"new")
        #expect(!fm.fileExists(atPath:root.path))
        try fm.createDirectory(at:old.deletingLastPathComponent(),withIntermediateDirectories:true)
        try Data("old".utf8).write(to:old)
        try Installer.moveSkill(from:old,to:new,text:"new")
        #expect(try String(contentsOf:new,encoding:.utf8) == "new")
        #expect(!fm.fileExists(atPath:old.deletingLastPathComponent().path))
        // 旧目录是链接：两头都不动，也不另装一份
        let mine = root.appendingPathComponent("mine"), link = root.appendingPathComponent("b/offstage")
        try fm.createDirectory(at:mine,withIntermediateDirectories:true)
        try Data("mine".utf8).write(to:mine.appendingPathComponent("SKILL.md"))
        try fm.createDirectory(at:link.deletingLastPathComponent(),withIntermediateDirectories:true)
        try fm.createSymbolicLink(at:link,withDestinationURL:mine)
        let other = root.appendingPathComponent("b/\(Installer.skill)/SKILL.md")
        try Installer.moveSkill(from:link.appendingPathComponent("SKILL.md"),to:other,text:"new")
        #expect(!fm.fileExists(atPath:other.path))
        #expect(try String(contentsOf:mine.appendingPathComponent("SKILL.md"),encoding:.utf8) == "mine")
    }

    @Test func missingBundleFilesCannotReportSuccess() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let link = root.appendingPathComponent("test")
        let tool = URL(fileURLWithPath:"/usr/bin/true")
        #expect(throws: (any Error).self) {
            try Installer.writeTools(link:link,executable:tool,skills:[link],text:nil)
        }
        #expect(throws: (any Error).self) {
            try Installer.writeTools(link:link,executable:link,skills:[],text:nil)
        }
        #expect(!FileManager.default.fileExists(atPath:root.path))
    }

    @Test func onlyFirstBindingNotifiesEvenAcrossPauseAndRebind() {
        var starts = TaskStarts()
        #expect(starts.update(live:["one"],ready:[]) == [])
        #expect(starts.update(live:["one"],ready:["one"]) == ["one"])
        #expect(starts.update(live:["one"],ready:[]) == [])
        #expect(starts.update(live:["one","two"],ready:["one","two"]) == ["two"])
        #expect(starts.update(live:[],ready:[]).isEmpty)
        #expect(!starts.started("one"))
    }

    @Test func hoverSuspendsRatherThanResetsDismissal() {
        var countdown = NoticeLifetime(last:100)
        let events = [countdown.expired(at:104,hovering:false), countdown.expired(at:162,hovering:true),
                      countdown.expired(at:163,hovering:false), countdown.expired(at:164,hovering:false)]
        #expect(events == [false,false,false,true])
    }

    @MainActor @Test func noticeAvoidsThePointerOnOffsetScreens() {
        let area = CGRect(x:-1440,y:88,width:1440,height:813)
        let size = CGSize(width:356,height:68)
        let ordinary = AgentActivity.placement(in:area,size:size,pointer:CGPoint(x:-800,y:300))
        let pointer = CGPoint(x:ordinary.midX,y:ordinary.midY)
        let moved = AgentActivity.placement(in:area,size:size,pointer:pointer)
        #expect(area.contains(moved))
        #expect(!ordinary.intersects(moved))
        #expect(!moved.contains(pointer))
    }
}
