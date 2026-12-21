import AppKit
import SwiftUI
import OffstageKit

struct QuickSetup: View {
    @ObservedObject var controller: SetupController
    @EnvironmentObject private var m: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var selection

    private var page: SetupController.Page { controller.page }
    private var step: Int {
        switch page {
        case .permissions, .location: return 0
        case .tools, .connection: return 1
        default: return 2
        }
    }
    private var animation: Animation { reduceMotion ? .linear(duration:0.13) : .easeOut(duration:0.22) }
    private var transition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with:.offset(x:12))
    }
    private var icon: some View { Image(nsImage:NSApp.applicationIconImage).resizable() }

    var body: some View {
        Group {
            if page == .about { about }
            else {
                HStack(spacing:0) {
                    rail.frame(width:208)
                    VStack(alignment:.leading,spacing:14) {
                        Group {
                            switch page {
                            case .location: location
                            case .permissions: permissions
                            case .tools: tools
                            case .connection: result
                            case .learn: learn
                            case .about: EmptyView()
                            }
                        }
                        if let error = controller.message {
                            Text(error).font(.caption).foregroundStyle(Theme.redText).lineLimit(2).help(error)
                        }
                        Spacer(minLength:0)
                        footer
                    }
                    .padding(.horizontal,30).padding(.top,33).padding(.bottom,22)
                    .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
                    .id(page).transition(transition)
                }
            }
        }
        .foregroundStyle(Theme.text).tint(Theme.accentFill)
        .frame(width:page == .about ? 345 : 702,height:page == .about ? 380 : 470)
        .background(Color(nsColor:.windowBackgroundColor))
        .ignoresSafeArea()
        .animation(animation,value:page).animation(animation,value:controller.agentLesson)
        .task(id:page) {
            guard page == .permissions else { return }
            while !Task.isCancelled {
                controller.refresh()
                try? await Task.sleep(for:.seconds(1))
            }
        }
        .onExitCommand {
            if page == .about { controller.backFromAbout() } else { controller.close() }
        }
    }

    private var rail: some View {
        VStack(alignment:.leading,spacing:4) {
            Button { controller.go(.about) } label: {
                HStack(spacing:7) {
                    icon.frame(width:53,height:53)
                    Text(verbatim:"Offstage").font(.system(size:21, weight:.bold))
                }
            }.buttonStyle(.plain).padding(.top,55).padding(.bottom,13)
                .focusEffectDisabled().accessibilityIdentifier("setup.about")
            let names = [L("系统权限","Permissions"),L("连接 Agent","Connect agents"),L("快速上手","Quick start")]
            ForEach(0..<3,id:\.self) { index in
                let active = step == index
                HStack(spacing:10) {
                    Group {
                        if step > index && (index == 0 || m.cliConnected == true) { Image(systemName:"checkmark") }
                        else { Text("\(index+1)") }
                    }
                    .font(.system(size:11.5,weight:.semibold))
                    .frame(width:20,height:20).foregroundStyle(active ? .white : Theme.mist)
                    .background(active ? Theme.accentFill : Theme.accentWash,in:Circle())
                    Text(names[index]).font(.system(size:13,weight:active ? .semibold : .medium))
                        .foregroundStyle(active ? Theme.accent : Theme.text2)
                    Spacer(minLength:0)
                }.padding(.horizontal,11).frame(height:38)
                    .background {
                        if active {
                            RoundedRectangle(cornerRadius:10).fill(Theme.card).shadow(color:.black.opacity(0.07),radius:2,y:1)
                                .matchedGeometryEffect(id:"step",in:selection)
                        }
                    }
            }
            Spacer()
            SetupIllustration().frame(height:162)
        }.padding(.horizontal,15)
            .background(LinearGradient(colors:[Theme.dyn(0xF2F6FF,0x222D42),Theme.dyn(0xE7F1FB,0x182742),
                                                Theme.dyn(0xBCCEF2,0x283557)],startPoint:.topLeading,endPoint:.bottomTrailing))
            .overlay(alignment:.trailing) { Divider() }
    }

    private func heading(_ title: String, _ detail: String = "") -> some View {
        VStack(alignment:.leading,spacing:8) {
            Text(title).font(.system(size:22,weight:.bold)).fixedSize(horizontal:false,vertical:true)
            if !detail.isEmpty {
                Text(detail).foregroundStyle(Theme.text2).lineSpacing(3).fixedSize(horizontal:false,vertical:true)
            }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing:0,content:content)
            .background(Theme.card,in:RoundedRectangle(cornerRadius:13))
            .overlay(RoundedRectangle(cornerRadius:13).strokeBorder(Theme.line))
    }

    private func row<Control: View>(_ symbol: String,_ title: String,_ detail: String,code: Bool = false,
                                    @ViewBuilder button: () -> Control) -> some View {
        HStack(spacing:11) {
            Image(systemName:symbol).font(.system(size:17,weight:.medium))
                .foregroundStyle(Theme.accent).frame(width:34,height:34)
                .background(Theme.accentWash,in:RoundedRectangle(cornerRadius:10))
            VStack(alignment:.leading,spacing:3) {
                Text(title).fontWeight(.semibold)
                Text(detail).font(.system(size:11.5,design:code ? .monospaced : .default))
                    .foregroundStyle(Theme.text2).lineLimit(2).textSelection(.enabled)
            }
            Spacer(minLength:0)
            button()
        }.padding(.horizontal,13).frame(height:code ? 60 : 78)
    }

    private func note(_ text: String, warning: Bool = false) -> some View {
        HStack(alignment:.top,spacing:7) {
            Image(systemName:warning ? "exclamationmark.triangle":"info.circle").foregroundStyle(warning ? Theme.amberText : Theme.accent)
            Text(text).foregroundStyle(Theme.text2).lineSpacing(2).fixedSize(horizontal:false,vertical:true)
        }.font(.system(size:12))
    }

    private func check(_ title: String) -> some View {
        Label(title,systemImage:"checkmark").font(.system(size:12,weight:.medium)).foregroundStyle(Theme.greenText)
    }

    @ViewBuilder private var location: some View {
        heading(L("先将 Offstage 放入「应用程序」","Move Offstage to Applications"),
                L("请在访达中拖入应用，再从「应用程序」启动。","Drag the app in Finder, then launch the installed copy."))
        HStack(spacing:32) {
            icon.frame(width:76,height:76)
            Image(systemName:"chevron.right.2").foregroundStyle(Theme.mist)
            Image(systemName:"folder.fill").font(.system(size:65)).foregroundStyle(.blue.gradient)
        }.frame(maxWidth:.infinity).padding(.vertical,30)
        note(L("安装后推出镜像，只保留一个 Offstage 在运行。","Eject the disk image after installation. Keep only one copy running."))
    }

    @ViewBuilder private var permissions: some View {
        heading(L("开启两项系统权限","Allow two permissions"),
                L("在「系统设置 → 隐私与安全性」中为 Offstage 打开以下两项。","Enable both for Offstage in System Settings → Privacy & Security."))
        card {
            row("display",L("屏幕录制","Screen Recording"),L("显示窗口缩略图、预览和录制画面","Show thumbnails, previews and recordings")) {
                permission(m.screenOK, id:"screen") { controller.requestScreen() }
            }
            Divider()
            row("cursorarrow",L("辅助功能","Accessibility"),L("移动窗口，并向指定窗口发送操作","Move windows and send input to the target")) {
                permission(m.axOK, id:"accessibility") { m.requestAccessibility() }
            }
        }
        note(controller.restartNeeded ?
             L("在系统设置中开启后，重新打开 Offstage 来核验屏幕录制权限。","After enabling Screen Recording, reopen Offstage to verify permission.") :
             L("继续时会试读本设置窗口。如果 macOS 询问是否允许绕过系统窗口选择器，请选择「允许」。",
               "Continue to test this window. If macOS asks to bypass the system window picker, choose Allow."))
    }

    @ViewBuilder private func permission(_ granted: Bool,id: String,action: @escaping () -> Void) -> some View {
        if granted { check(L("已开启","Enabled")) }
        else {
            Button(action:action) {
                HStack(spacing:5) {
                    Text(L("去开启","Open"))
                    Image(systemName:"arrow.up.right").font(.system(size:10))
                }.fontWeight(.medium).foregroundStyle(Theme.accent).padding(.horizontal,10).frame(height:27)
                    .background(Theme.accentWash,in:RoundedRectangle(cornerRadius:7))
            }.buttonStyle(.plain).accessibilityIdentifier("setup." + id)
        }
    }

    @ViewBuilder private var tools: some View {
        heading(L("让 Agent 使用 Offstage","Connect your AI agents"),
                L("安装命令行和所选的 Skill，让 Agent 使用虚拟屏。只想自己操作，可以跳过。",
                  "Install the CLI and selected skills to use a virtual display. You can skip this for manual use."))
        card {
            row("terminal",L("offstage 命令行","offstage CLI"),"~/.local/bin/offstage",code:true) {
                if m.cliInstalled { check(L("已安装","Installed")) }
                else { Text(L("一并安装","Included")).font(.caption).foregroundStyle(Theme.text2) }
            }
            ForEach(Installer.targets.reversed()) { target in
                Divider()
                row(target.name == "Claude Code" ? "asterisk":"sparkles",target.name+" Skill",target.label,code:true) {
                    switch m.skillStates[target.id] ?? .noAgent {
                    case .installed: check(L("已安装","Installed"))
                    case .noAgent: Text(L("未检测到","Not detected")).font(.caption).foregroundStyle(Theme.text2)
                    case .missing:
                        Toggle(target.name,isOn:Binding(get:{ controller.selection.contains(target.id) },set:{ on in
                            if on { controller.selection.insert(target.id) } else { controller.selection.remove(target.id) }
                        })).toggleStyle(.checkbox).labelsHidden().accessibilityIdentifier("setup.skill."+target.id)
                    }
                }
            }
        }
        if controller.message == nil {
            note(L("仅安装到当前账户。已安装的 Skill 会随 Offstage 更新。","For this account only. Installed skills update with Offstage."))
        }
    }

    @ViewBuilder private var result: some View {
        let connected = m.cliConnected == true
        heading(connected ? L("命令行已连接 Offstage","The CLI is connected") : L("已安装，连接未成功","Installed, but not connected"),
                connected ? L("已收到 Offstage 的响应。新开一次 Agent 会话以加载 Skill。","Offstage replied. Start a new agent session to load skills.") :
                L("命令行没有收到当前应用的响应。","No reply from the current application."))
        card {
            installedRow("offstage CLI")
            ForEach(Installer.targets.reversed()) { item in
                if m.skillStates[item.id] == .installed { Divider(); installedRow(item.name+" Skill") }
            }
            Divider()
            HStack {
                Text(L("应用连接","App connection")); Spacer()
                if connected { check(L("已连接","Connected")) }
                else { Text(L("未连接","Offline")).foregroundStyle(Theme.amberText) }
            }.padding(.horizontal,14).frame(height:40)
        }.accessibilityIdentifier("setup.results")
        if connected {
            HStack {
                Text(verbatim:"~/.local/bin/offstage status").font(.system(size:11.5,design:.monospaced)).textSelection(.enabled)
                Spacer()
                copyButton("~/.local/bin/offstage status")
            }.padding(10).background(Theme.fill,in:RoundedRectangle(cornerRadius:10))
        } else {
            note(L("请先结束任务和录制，正常退出所有副本。推出镜像，仅从「应用程序」重新打开。","Finish tasks and recordings, quit all copies, eject the disk image, and reopen only from Applications."),warning:true)
        }
    }

    private func installedRow(_ name: String) -> some View {
        HStack { Text(name); Spacer(); check(L("已安装","Installed")) }.padding(.horizontal,14).frame(height:40)
    }

    private func copyButton(_ text: String) -> some View {
        Button { controller.copy(text) } label: {
            Label(controller.copied ? L("已复制","Copied") : L("复制","Copy"),systemImage:controller.copied ? "checkmark":"doc.on.doc")
        }.buttonStyle(.plain).foregroundStyle(Theme.accent)
    }

    private var prompt: String {
        L("请用 Offstage 在虚拟屏上测试指定的 Safari 测试窗口，检查「下一站」能否切换图片。只操作这个窗口，逐步报告进度和结果。连接失败就停下，不要改用主屏。",
          "Use Offstage to check that “Next stop” changes the photo in the specified Safari test window on a virtual display. Only use that window. Report steps and results. Stop if unavailable. Never fall back to my main display.")
    }
    @ViewBuilder private var learn: some View {
        heading(L("试试你的第一块虚拟屏","Try your first virtual display"))
        Picker(L("使用方式","How to use Offstage"),selection:$controller.agentLesson) {
            Text(L("自己操作","On my own")).tag(false)
            Text(L("交给 Agent","With an agent")).tag(true)
        }.pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("setup.lessons")
        if controller.agentLesson {
            Text(L("在新会话中指定一个测试窗口，再将下面的指令发给 Agent。","Identify your test window in a new session and send this prompt.")).foregroundStyle(Theme.text2)
            card {
                VStack(alignment:.leading,spacing:10) {
                    Text(prompt).lineSpacing(3).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                    HStack { Spacer(); copyButton(prompt) }
                }.padding(14)
            }.transition(transition)
            if m.cliConnected == true {
                note(L("任务开始后，点击菜单栏的 Agent 标记即可预览。","Click the Agent indicator in the menu bar to watch a task."))
            } else {
                Button(L("检查命令行与 Skill","Check the CLI and skills")) { controller.go(.tools) }
                    .buttonStyle(.plain).foregroundStyle(Theme.accent)
            }
        } else {
            card {
                lesson(1,L("打开菜单栏中的 Offstage","Open Offstage in the menu bar"),L("点击 Offstage 图标，选择一个应用窗口。","Click the Offstage icon and choose an app window."))
                Divider()
                lesson(2,L("点击「录制」","Click Record"),L("窗口会移到虚拟屏，点缩略图就能预览。","The window moves to a virtual display. Click its thumbnail to watch."))
                Divider()
                lesson(3,L("录完点「停止」","Click Stop when finished"),L("窗口回到原位，视频保存在 ","Your window returns. Find the video in ") + (m.outputDir as NSString).abbreviatingWithTildeInPath)
            }.transition(transition)
            Button { controller.close(); m.showOverview() } label: {
                Label(L("也可以到「这台 Mac」整理窗口","Organize windows in This Mac"),systemImage:"square.grid.2x2")
            }.buttonStyle(.plain).foregroundStyle(Theme.accent).accessibilityIdentifier("setup.windows")
        }
    }

    private func lesson(_ n: Int,_ title: String,_ detail: String) -> some View {
        HStack(spacing:12) {
            Text("\(n)").font(.caption.bold()).foregroundStyle(Theme.accent).frame(width:24,height:24).background(Theme.accentWash,in:Circle())
            VStack(alignment:.leading,spacing:3) {
                Text(title).fontWeight(.semibold)
                Text(detail).font(.system(size:11.5)).foregroundStyle(Theme.text2).lineLimit(2).truncationMode(.middle)
            }
            Spacer()
        }.frame(height:62).padding(.horizontal,13)
    }

    private func primary(_ title: String,_ id: String,action: @escaping () -> Void) -> some View {
        Button(action:action) {
            HStack(spacing:5) {
                if controller.busy { ProgressView().controlSize(.small) }
                Text(title).fontWeight(.medium)
            }.padding(.horizontal,8).frame(minHeight:22)
        }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("setup."+id)
    }

    private var footer: some View {
        HStack(spacing:10) {
            switch page {
            case .location:
                Spacer()
                primary(L("从「应用程序」打开","Open from Applications"),"openInstalled") {
                    controller.reopen(URL(fileURLWithPath:"/Applications/Offstage.app"))
                }
            case .permissions:
                Text(L("已开启 ","Enabled ") + "\((m.axOK ? 1 : 0) + (m.screenOK ? 1 : 0)) / 2")
                    .font(.caption).foregroundStyle(Theme.text2)
                Spacer()
                primary(controller.restartNeeded ? L("重新打开并继续","Reopen and continue") : L("继续","Continue"),"continue") {
                    controller.continueSetup()
                }.disabled(!m.axOK || (!m.screenOK && !controller.restartNeeded))
            case .tools:
                Button(L("上一步","Back")) { controller.go(.permissions) }
                Spacer()
                Button(L("跳过","Skip")) { controller.go(.learn) }.accessibilityIdentifier("setup.skip")
                let installed = m.cliInstalled && controller.selection.isEmpty
                primary(installed ? L("检查连接","Check connection") : controller.selection.isEmpty ?
                        L("仅安装命令行","Install CLI only") : L("一键安装","Install all selected"), "install") {
                    if installed { controller.check(showResult:true) } else { controller.install() }
                }
            case .connection:
                Button(L("管理安装","Manage")) { controller.go(.tools) }
                Spacer()
                if m.cliConnected != true {
                    Button(L("稍后处理","Later")) { controller.go(.learn) }
                    primary(L("重新检查","Check again"),"retry") { controller.check(showResult:true) }
                } else {
                    primary(L("看看怎么用","Quick start"),"learn") { controller.go(.learn) }
                }
            case .learn:
                Button(L("上一步","Back")) { controller.go(.tools) }
                Spacer()
                if controller.agentLesson {
                    Button(L("完成","Done")) { controller.close() }
                    primary(L("演示任务启动","Demo task start"),"demo") {
                        controller.close()
                        m.activity.tryExample()
                    }.disabled(!m.tasks.isEmpty)
                } else {
                    primary(L("打开菜单栏","Open menu"),"menu") { controller.openMenu() }
                }
            case .about: EmptyView()
            }
        }.buttonStyle(.plain).disabled(controller.busy)
    }

    private var about: some View {
        VStack(spacing:14) {
            icon.frame(width:160,height:160)
            Text(verbatim:"Offstage").font(.system(size:25,weight:.bold))
            Text(L("给 Agent 一张独立的虚拟桌面","A separate virtual desktop for your agent")).foregroundStyle(Theme.text2)
            HStack(spacing: 5) {
                Image(nsImage: StatusIcon.image(.idle(warn: false))).accessibilityHidden(true)
                Text(L("菜单栏应用 · macOS", "Menu bar app · macOS"))
            }
            .font(.caption).foregroundStyle(Theme.text2)
            Button(L("返回","Back")) { controller.backFromAbout() }.keyboardShortcut(.defaultAction)
        }.padding(.top,16)
    }
}

private struct SetupIllustration: View {
    var body: some View {
        ZStack {
            VStack(alignment:.leading,spacing:8) {
                ForEach(0..<4,id:\.self) { i in
                    Capsule().fill(i == 0 ? Color.blue.opacity(0.4) : .gray.opacity(0.25))
                        .frame(width:i == 0 ? 46 : 93,height:4)
                }
            }.frame(width:138,height:92).background(.white.opacity(0.55),in:RoundedRectangle(cornerRadius:11))
                .rotationEffect(.degrees(-10)).offset(x:-18,y:-18)
            VStack(spacing:0) {
                HStack(spacing:3) {
                    ForEach(0..<3,id:\.self) { _ in Circle().fill(.gray.opacity(0.55)).frame(width:4,height:4) }
                    Spacer()
                }.padding(6).background(.white)
                ZStack {
                    LinearGradient(colors:[Color(nsColor:NSColor(hex:0xB8D0EB)),Theme.mist],startPoint:.top,endPoint:.bottom)
                    Image(systemName:"mountain.2.fill").resizable().scaledToFit().foregroundStyle(.white.opacity(0.8)).padding(12)
                }
            }.frame(width:138,height:92).clipShape(RoundedRectangle(cornerRadius:11))
                .overlay(RoundedRectangle(cornerRadius:11).strokeBorder(.white.opacity(0.8)))
                .shadow(color:.black.opacity(0.18),radius:9,y:7).rotationEffect(.degrees(7)).offset(x:16,y:12)
            Image(systemName:"cursorarrow").font(.system(size:25,weight:.bold)).foregroundStyle(Theme.accentFill)
                .shadow(color:.white,radius:1).offset(x:62,y:49)
        }.accessibilityHidden(true)
    }
}
