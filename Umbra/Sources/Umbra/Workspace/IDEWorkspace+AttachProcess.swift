import AppKit
import Penumbra

/// Run ▸ Attach to Process…: the palette lists this user's processes for the Swift debugger.
extension IDEWorkspace {
    func showAttachToProcess() {
        let processes = IDEProcessList.current()
        let items = processes.map { (title: $0.name, subtitle: Optional("\($0.processID) · \($0.path)")) }
        palette.shared(for: host(for: workbench.activePaneID).textView)
            .presentList(title: "Attach to Process", items: items) { [weak self] index in
                guard processes.indices.contains(index) else { return }
                self?.debugger.attach(to: processes[index])
            }
    }
}
