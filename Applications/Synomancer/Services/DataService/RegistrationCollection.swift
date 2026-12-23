//
//  RegistrationCollection.swift
//  Synomancer
//
//  Created by Liu Wei on 9/21/24.
//

import Foundation

actor RegistrationCollection {
    var registrations = [String: DataAgent]()

    nonisolated func notify(_ update: any DatabaseChangeSet) {
        Task {
            await self.onUpdate(update)
            AppLog.application.debug("Notification Complete")
        }
    }

    nonisolated func add(
        withID id: String,
        force: Bool,
        agent: @Sendable @escaping () async -> DataAgent
    ) { Task { await self.append(withID: id, force: force, agent: agent) } }

    func append(
        withID id: String, force: Bool,
        agent: @Sendable @escaping () async -> DataAgent
    )
        async
    {
        if let registration = registrations[id], force {
            AppLog.application.debug("Overwriting \(id). Already exists.")
            await registration.finish()
        } else if registrations[id] != nil {
            AppLog.application.debug("Can't register \(id). Already exists.")
            return
        }
        AppLog.application.debug("Registering \(id)")
        let agent = await agent()
        agent.onCompleted {
            Task { await self.remove(withID: id, agentID: agent.agentID) }
        }
        registrations[id] = agent
        AppLog.application.debug("Registration Count \(self.registrations.count)")
    }

    func remove(withID id: String, agentID: UUID) {
        guard let agent = registrations[id] else {
            AppLog.application.warning("No matching registration with id: \(id)")
            return
        }
        guard agent.agentID == agentID else {
            AppLog.application.warning(
                "No matching registration with agentID: \(agentID)")
            return
        }
        registrations.removeValue(forKey: id)
        AppLog.application.debug("Registration Count \(self.registrations.count)")
    }

    func onUpdate(_ update: any DatabaseChangeSet) {
        for (id, registration) in registrations {
            AppLog.application.debug("Notifying \(id)")
            registration.onUpdate(update)
        }
    }
}
