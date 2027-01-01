import CoreKit

/// What the alert after the start says about saved data that could not be read.
struct LaunchProblem: Sendable, Equatable {
    let taskList: GRDBDownloadStore.OpenProblem?
    let historyLost: Bool

    init?(taskList: GRDBDownloadStore.OpenProblem?, historyLost: Bool) {
        guard taskList != nil || historyLost else { return nil }
        self.taskList = taskList
        self.historyLost = historyLost
    }

    var title: String {
        guard historyLost else { return "下载任务列表有问题" }
        return taskList == nil ? "历史记录有问题" : "下载任务列表和历史记录有问题"
    }

    var message: String {
        let history = "历史记录已损坏，已从空白重新开始。原文件已保留。已保存的视频不受影响。"
        switch taskList {
        case .damagedFileKept:
            let tasks = "任务列表文件已损坏，部分或全部任务可能已丢失。原文件已保留。"
            return tasks + (historyLost ? "\n" + history : "已保存的视频和下载记录不受影响。")
        case .unavailable:
            let tasks = "暂时打不开任务列表，以前的任务没有显示。请检查存储空间，然后重新打开 App。"
            return tasks + (historyLost ? "\n" + history : "")
        case nil:
            return history
        }
    }
}
