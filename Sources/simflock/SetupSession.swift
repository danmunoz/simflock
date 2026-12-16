import Foundation
import SimflockCore

/// `setup` in a terminal: step 1 (tick boxes), step 2 (default device), step 3 (review and the
/// question), then the result. The models and every line of text live in SimflockCore; this wires
/// them to `Terminal.form`, `Terminal.ask` and the output.
struct SetupSession {
    let planner: SetupPlanner
    let request: SimflockCore.SetupCommand.Request
    let yes: Bool

    private var home: String { planner.files.home.path(percentEncoded: false) }

    private func recapLine(_ text: String) {
        Output.writeStdout(TerminalText.truncate(text, to: Terminal.size.columns) + "\n")
    }

    private func cancelled() {
        Output.writeStdout("simflock setup cancelled; nothing changed.\n")
    }

    func run() throws {
        let style = Terminal.style
        let requested = request.defaultDevice == nil ? nil : try planner.device(request.defaultDevice)
        let automatic = try planner.device(nil)
        var states: [SetupItemID: SetupState] = [:]
        for item in planner.allItems where item.kind != .config { states[item] = try planner.state(item, device: automatic) }
        let paths = Dictionary(uniqueKeysWithValues: planner.allItems.map { ($0, planner.path($0).path(percentEncoded: false)) })
        var checklist = SetupChecklist(agents: planner.agents, states: states, paths: paths)

        let saved = try planner.savedDefaultDevice()
        var savedType: DeviceType?
        if case let .text(text) = saved { savedType = planner.deviceType(named: text) }
        var deviceStep = SetupDeviceStep(choices: planner.deviceChoices, saved: saved, savedType: savedType, requested: requested)

        var step = 1
        while step <= 2 {
            if step == 1 {
                let outcome = try Terminal.form(lines: { size in
                    let frame = TerminalFrame(
                        title: SetupChecklist.title, step: SetupChecklist.stepLabel, instruction: SetupChecklist.instruction,
                        hints: SetupChecklist.hints
                    )
                    let rows = TerminalFrame.contentRows(terminalRows: size.rows)
                    let width = TerminalFrame.width(columns: size.columns)
                    return frame.render(checklist.lines(home: home, width: width, rows: rows, style: style), size: size, style: style)
                }) { key in checklist.handle(key) }
                // Esc on the first step leaves, like `q` and Ctrl-C.
                guard outcome == .confirmed else { return cancelled() }
                recapLine(checklist.recap(style: style))
                Output.writeStdout("\n")
                step = 2
            } else {
                let outcome = try Terminal.form(lines: { size in
                    let frame = TerminalFrame(
                        title: SetupDeviceStep.title, step: SetupDeviceStep.stepLabel, instruction: SetupDeviceStep.instruction,
                        hints: SetupDeviceStep.hints
                    )
                    let rows = TerminalFrame.contentRows(terminalRows: size.rows)
                    let width = TerminalFrame.width(columns: size.columns)
                    let content = deviceStep.lines(
                        configPath: planner.configFile.path(percentEncoded: false), home: home, width: width, rows: rows, style: style
                    )
                    return frame.render(content, size: size, style: style)
                }) { key in deviceStep.handle(key) }
                switch outcome {
                case .confirmed:
                    recapLine(deviceStep.recap(style: style))
                    step = 3
                case .back:
                    Terminal.eraseLines(2)
                    step = 1
                case .cancelled, .pending:
                    return cancelled()
                }
            }
        }
        try review(checklist: checklist, device: deviceStep.device, saved: saved, savedType: savedType, style: style)
    }

    /// Step 3 and the result: the Replace questions, the review, the Write question, the writes.
    private func review(
        checklist: SetupChecklist, device: DeviceType?, saved: SavedDevice, savedType: DeviceType?, style: TerminalStyle
    ) throws {
        let columns = Terminal.size.columns
        let automatic = try planner.device(nil)
        let wanted = device ?? savedType ?? automatic
        var chosen = checklist.chosen
        // The device was picked in step 2, so a different saved one is replaced without a question.
        var replace: Set<SetupItemID> = []
        if device != nil {
            chosen.insert(.config, at: 0)
            replace.insert(.config)
        }
        for item in chosen where item != .config {
            guard case let .different(what) = checklist.states[item] else { continue }
            let who = item.harness.map { "\($0.displayName) " } ?? ""
            let path = TerminalText.abbreviate(planner.path(item).path(percentEncoded: false), home: home)
            if request.overwrite || Terminal.ask("\(who)\(item.title.lowercased()) at \(path) is \(what). Replace it?") {
                replace.insert(item)
            }
        }
        let plan = try planner.plan(chosen, device: wanted, replace: replace)
        var lines = SetupReview.heading(columns: columns, style: style)
        lines.insert("", at: 0)
        var body = SetupReview.lines(plan, home: home, style: style, nothingChosen: chosen.isEmpty)
        let hasChanges = SetupReview.changeCount(plan, home: home) > 0
        let asks = hasChanges && !request.dryRun && !yes
        if !asks, body.last == "" { body.removeLast() }
        Output.writeStdout((lines + body).joined(separator: "\n") + "\n")

        var done = plan
        if hasChanges, !request.dryRun {
            if asks, !Terminal.ask(" Write these changes?") {
                Output.writeStdout("\nNothing written.\n")
                return
            }
            done = try planner.apply(plan)
        }
        let after = try planner.savedDefaultDevice()
        var isKnown = true
        if case let .text(text) = after { isKnown = planner.deviceType(named: text) != nil }
        let result = SetupResult(
            plan: done, dryRun: request.dryRun, agents: planner.agents,
            states: try SimflockCore.SetupCommand.states(planner: planner, device: wanted), saved: after, savedIsKnown: isKnown,
            device: device
        )
        Output.writeStdout(result.lines(home: home, width: TerminalFrame.width(columns: columns), style: style).joined(separator: "\n") + "\n")
    }
}

/// `setup --remove` in a terminal with no item flag: the review, the question and the result as text.
struct SetupRemoveSession {
    let remover: SetupRemover
    let request: SimflockCore.SetupCommand.Request
    let yes: Bool

    func run() throws {
        let style = Terminal.style
        let columns = Terminal.size.columns
        let home = remover.files.home.path(percentEncoded: false)
        let plan = try remover.plan(try SimflockCore.SetupCommand.removalItems(request))
        let hasChanges = SetupReview.entryCount(plan, home: home) > 0
        let asks = hasChanges && !request.dryRun && !yes
        var body = SetupReview.lines(plan, home: home, style: style)
        if !asks, body.last == "" { body.removeLast() }
        Output.writeStdout(([""] + SetupReview.removalHeading(columns: columns, style: style) + body).joined(separator: "\n") + "\n")
        var done = plan
        if hasChanges, !request.dryRun {
            if asks, !Terminal.ask(" Remove these?") {
                Output.writeStdout("\nNothing removed.\n")
                return
            }
            done = try remover.apply(plan)
        }
        let width = TerminalFrame.width(columns: columns)
        Output.writeStdout(SetupRemovalResult.lines(done, dryRun: request.dryRun, home: home, width: width, style: style).joined(separator: "\n") + "\n")
    }
}
