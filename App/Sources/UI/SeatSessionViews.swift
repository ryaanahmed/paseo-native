import PaseoKit
import SwiftUI

struct SeatStatusMark: View {
    let bucket: StatusBucket?

    var body: some View {
        if let bucket {
            StatusDot(bucket: bucket)
        } else {
            Circle().stroke(Theme.muted).frame(width: 7, height: 7)
        }
    }
}

struct SeatSessionLabel: View {
    let line: SeatSessionLine

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            SeatStatusMark(bucket: line.bucket)
            Text(line.title).fixedSize()
            if let model = line.model {
                Text(model).foregroundStyle(Theme.muted).lineLimit(1).layoutPriority(1)
            }
            if let context = line.context {
                Text(context).foregroundStyle(Theme.muted).fixedSize()
            }
            Text(line.status).foregroundStyle(Theme.muted).lineLimit(1)
        }
    }
}

struct SeatWorkersList: View {
    @Environment(AppModel.self) private var model
    let parents: [SeatWorkerParents]
    let dismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(parents) { group in
                if let host = model.host(group.serverId) {
                    // The list's child subscriptions must follow changes to the parents as well as host changes.
                    SessionWorkersList(host: host, parentIds: group.agentIds, dismiss: dismiss)
                        .id(group.agentIds)
                }
            }
        }
    }
}
