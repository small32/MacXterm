import AppKit

public enum RDPCertificateAlert {
    public static let prompt: RDPCertificatePrompt = { info in
        await MainActor.run {
            guard !Task.isCancelled else { return false }
            let app = NSApplication.shared
            if app.activationPolicy() == .prohibited {
                guard app.setActivationPolicy(.accessory) else { return false }
                if #available(macOS 14, *) { app.activate() }
                else { app.activate(ignoringOtherApps: true) }
            }
            return runModal(makeAlert(for: info))
        }
    }

    @MainActor
    static func runModal(_ alert: NSAlert) -> Bool {
        // AppKit 的一个按钮只能绑定一个快捷键；回车和 Esc 都要取消，不能因焦点移动而确认例外。
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window === alert.window, NSApp.modalWindow === alert.window,
                  ["\r", "\u{3}", "\u{1b}"].contains(event.charactersIgnoringModifiers) else { return event }
            NSApp.stopModal(withCode: .cancel)
            return nil
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        return alert.runModal() == .alertSecondButtonReturn && !Task.isCancelled
    }

    @MainActor
    static func makeAlert(for info: RDPCertificateInfo) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.icon = NSImage(named: NSImage.cautionName)
        alert.messageText = "无法验证 RDP 服务器的身份"
        let reason = info.failureReason ?? "服务器证书未通过验证"
        alert.informativeText = "\(reason)。请先向管理员核对证书指纹。\n\n跳过后，此地址和端口将记住该指纹，之后只有证书指纹一致才继续连接；证书被替换为其他指纹时会重新提示，不再无条件放行。"

        let host = info.host.contains(":") ? "[\(info.host)]" : info.host
        let details = NSStackView()
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 3
        let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let width = ceil((String(repeating: "0", count: 48) as NSString).size(withAttributes: [.font: mono]).width) + 4
        func addDetail(_ label: String, _ value: String, font: NSFont = .systemFont(ofSize: 13)) {
            let heading = NSTextField(labelWithString: label)
            heading.font = .systemFont(ofSize: 11, weight: .medium)
            heading.textColor = .secondaryLabelColor
            let field = NSTextField(wrappingLabelWithString: value)
            field.font = font
            field.isSelectable = true
            field.lineBreakMode = .byCharWrapping
            field.preferredMaxLayoutWidth = width
            field.widthAnchor.constraint(equalToConstant: width).isActive = true
            details.addArrangedSubview(heading)
            details.addArrangedSubview(field)
            details.setCustomSpacing(10, after: field)
        }
        addDetail("服务器", "\(host):\(info.port)")
        addDetail("证书名称（CN）", displayName(info.commonName))
        addDetail("SHA-256 指纹", info.sha256Fingerprint, font: mono)
        details.setFrameSize(details.fittingSize)
        alert.accessoryView = details

        let cancel = alert.addButton(withTitle: "取消")
        let skip = alert.addButton(withTitle: "跳过并记住")
        skip.hasDestructiveAction = true
        skip.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        return alert
    }

    private static func displayName(_ name: String?) -> String {
        // 证书名称由对端控制，不能用换行或双向控制符伪造其他字段。
        let cleaned = (name ?? "").components(separatedBy: CharacterSet.controlCharacters.union(.newlines))
            .joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if cleaned.isEmpty { return "未提供" }
        return cleaned.count > 128 ? String(cleaned.prefix(128)) + "…" : cleaned
    }
}
