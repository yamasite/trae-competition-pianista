import Foundation
import CoreMIDI
import QuartzCore

/// 最小可用的 CoreMIDI 输入封装：监听所有外部 MIDI 源的 Note On 事件。
final class MIDIInput {

    private let onHit: (KeyHit) -> Void
    private let onConnectionChanged: (Bool) -> Void

    private var client = MIDIClientRef()
    private var port = MIDIPortRef()
    private var connectedSources: Set<MIDIEndpointRef> = []

    init(onHit: @escaping (KeyHit) -> Void,
         onConnectionChanged: @escaping (Bool) -> Void) {
        self.onHit = onHit
        self.onConnectionChanged = onConnectionChanged
    }

    func start() throws {
        let clientStatus = MIDIClientCreateWithBlock("Pianista.MIDIClient" as CFString,
                                                     &client) { [weak self] notification in
            self?.handleNotification(notification)
        }
        guard clientStatus == noErr else {
            throw NSError(domain: "MIDI", code: Int(clientStatus))
        }

        let portStatus = MIDIInputPortCreateWithProtocol(client,
                                                         "Pianista.InputPort" as CFString,
                                                         ._1_0,
                                                         &port) { [weak self] eventList, _ in
            self?.handleEventList(eventList)
        }
        guard portStatus == noErr else {
            throw NSError(domain: "MIDI", code: Int(portStatus))
        }

        connectAllSources()
    }

    func stop() {
        for source in connectedSources {
            MIDIPortDisconnectSource(port, source)
        }
        connectedSources.removeAll()
        if port != 0 { MIDIPortDispose(port); port = 0 }
        if client != 0 { MIDIClientDispose(client); client = 0 }
        onConnectionChanged(false)
    }

    // MARK: - 私有

    private func connectAllSources() {
        let count = MIDIGetNumberOfSources()
        for i in 0..<count {
            let source = MIDIGetSource(i)
            if source != 0 && !connectedSources.contains(source) {
                if MIDIPortConnectSource(port, source, nil) == noErr {
                    connectedSources.insert(source)
                }
            }
        }
        onConnectionChanged(!connectedSources.isEmpty)
    }

    private func handleNotification(_ notification: UnsafePointer<MIDINotification>) {
        let id = notification.pointee.messageID
        if id == .msgObjectAdded || id == .msgObjectRemoved || id == .msgSetupChanged {
            connectAllSources()
        }
    }

    private func handleEventList(_ eventList: UnsafePointer<MIDIEventList>) {
        let list = eventList.pointee
        let now = CACurrentMediaTime()

        withUnsafePointer(to: list.packet) { firstPtr in
            var packetPtr = firstPtr
            for _ in 0..<list.numPackets {
                let packet = packetPtr.pointee
                let wordCount = Int(packet.wordCount)
                withUnsafePointer(to: packet.words) { wordsTuplePtr in
                    wordsTuplePtr.withMemoryRebound(to: UInt32.self, capacity: 64) { wordsPtr in
                        var w = 0
                        while w < wordCount {
                            let word = wordsPtr[w]
                            let messageType = (word >> 28) & 0xF
                            switch messageType {
                            case 0x2: // MIDI 1.0 Channel Voice in UMP
                                let status = UInt8((word >> 16) & 0xFF)
                                let note = UInt8((word >> 8) & 0xFF)
                                let velocity = UInt8(word & 0xFF)
                                let isNoteOn = (status & 0xF0 == 0x90) && velocity > 0
                                let isNoteOff = (status & 0xF0 == 0x80) ||
                                                ((status & 0xF0 == 0x90) && velocity == 0)
                                if isNoteOn {
                                    onHit(KeyHit(midi: note, timestamp: now, isOn: true))
                                } else if isNoteOff {
                                    onHit(KeyHit(midi: note, timestamp: now, isOn: false))
                                }
                                w += 1
                            case 0x4: // MIDI 2.0 Channel Voice (2 words)
                                let status = UInt8((word >> 16) & 0xFF)
                                let note = UInt8((word >> 8) & 0xFF)
                                let velocity = wordsPtr[w + 1] >> 16
                                let isNoteOn = (status & 0xF0 == 0x90) && velocity > 0
                                let isNoteOff = (status & 0xF0 == 0x80) ||
                                                ((status & 0xF0 == 0x90) && velocity == 0)
                                if w + 1 < wordCount {
                                    if isNoteOn {
                                        onHit(KeyHit(midi: note, timestamp: now, isOn: true))
                                    } else if isNoteOff {
                                        onHit(KeyHit(midi: note, timestamp: now, isOn: false))
                                    }
                                }
                                w += 2
                            case 0x0, 0x1: // Utility / System
                                w += 1
                            case 0x3, 0x5: // Data 64 / 128
                                w += messageType == 0x3 ? 2 : 4
                            default:
                                w += 1
                            }
                        }
                    }
                }
                packetPtr = UnsafePointer(MIDIEventPacketNext(packetPtr))
            }
        }
    }
}
