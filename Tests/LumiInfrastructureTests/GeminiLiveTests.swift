import Foundation
import LumiApplication
import LumiDomain
@testable import LumiInfrastructure
import Testing

@Suite("Gemini 3.8 Live wire codec, token source, and Scheme B adapter")
struct GeminiLiveTests {
    // MARK: - Wire Codec

    @Test("setup message encodes models/gemini-3.8-live, Leda voice, and NON_BLOCKING tools")
    func setupMessageEncodesModelVoiceAndTools() throws {
        let config = GeminiLiveConfiguration(
            model: "models/gemini-3.8-live",
            voice: "Leda",
            instructions: "Test system instruction",
            usesExternalGreeting: true,
            allowsConversationClosing: true
        )
        let data = try GeminiLiveWireEncoder.setupMessage(
            configuration: config,
            enablesWeeklySummaryTool: true,
            enablesVisitorEnrollmentTools: false,
            enablesMemberMemoryTool: true
        )
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let setup = try #require(root["setup"] as? [String: Any])
        #expect(setup["model"] as? String == "models/gemini-3.8-live")

        let genConfig = try #require(setup["generationConfig"] as? [String: Any])
        #expect(genConfig["responseModalities"] as? [String] == ["AUDIO"])
        #expect(genConfig["maxOutputTokens"] as? Int == 512)
        let speechConfig = try #require(genConfig["speechConfig"] as? [String: Any])
        let voiceConfig = try #require(speechConfig["voiceConfig"] as? [String: Any])
        let prebuilt = try #require(voiceConfig["prebuiltVoiceConfig"] as? [String: Any])
        #expect(prebuilt["voiceName"] as? String == "Leda")

        let tools = try #require(setup["tools"] as? [[String: Any]])
        let declarations = try #require(tools.first?["functionDeclarations"] as? [[String: Any]])
        let names = Set(declarations.compactMap { $0["name"] as? String })
        #expect(names == [
            "get_member_weekly_summary",
            "record_member_exercise_disclosure",
            "correct_member_exercise_disclosure",
            "end_conversation",
        ])
        for decl in declarations {
            #expect(decl["behavior"] as? String == "NON_BLOCKING")
        }
    }

    @Test("decoder parses setupComplete, audio chunks, interruption, turnComplete, and tool calls")
    func decoderParsesServerMessages() throws {
        let setupEvents = GeminiLiveWireDecoder.decode(Data(#"{"setupComplete":{}}"#.utf8))
        #expect(setupEvents == [.setupComplete])

        let pcmBytes = Data([0x01, 0x02, 0x03, 0x04])
        let audioJSON = """
        {
          "serverContent": {
            "modelTurn": {
              "parts": [
                {
                  "inlineData": {
                    "mimeType": "audio/pcm;rate=24000",
                    "data": "\(pcmBytes.base64EncodedString())"
                  }
                }
              ]
            },
            "turnComplete": true
          }
        }
        """
        let audioEvents = GeminiLiveWireDecoder.decode(Data(audioJSON.utf8))
        #expect(audioEvents == [.audioChunk(pcmBytes), .turnComplete])

        let interruptEvents = GeminiLiveWireDecoder.decode(
            Data(#"{"serverContent":{"interrupted":true}}"#.utf8)
        )
        #expect(interruptEvents == [.interrupted])

        let toolJSON = """
        {
          "toolCall": {
            "functionCalls": [
              {
                "id": "call-42",
                "name": "record_member_exercise_disclosure",
                "args": { "disclosure": "just_completed" }
              }
            ]
          }
        }
        """
        let toolEvents = GeminiLiveWireDecoder.decode(Data(toolJSON.utf8))
        #expect(toolEvents == [
            .toolCall(
                VoiceToolCall(
                    callID: "call-42",
                    kind: .recordExerciseDisclosure(.justCompleted)
                ),
                functionName: "record_member_exercise_disclosure"
            ),
        ])
    }

    // MARK: - Ephemeral Token Source

    @Test("derives /api/gemini/ephemeral-token from broker URL and never caches single-use tokens")
    func brokerTokenSourceDerivesURLAndDoesNotCache() async throws {
        let brokerURL = try #require(
            URL(string: "https://curves-lumi-realtime-preview.vercel.app/api/realtime/client-secret")
        )
        let derived = try #require(
            VercelGeminiEphemeralTokenSource.endpointURL(fromBrokerEndpoint: brokerURL)
        )
        #expect(
            derived.absoluteString == "https://curves-lumi-realtime-preview.vercel.app/api/gemini/ephemeral-token"
        )

        let validRawToken = Data(repeating: 0x42, count: 32)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let store = StubDeviceAuthStore(token: DeviceAuthorizationToken(
            rawValue: validRawToken
        ))
        let loader = StubGeminiTokenDataLoader(tokens: ["auth_tokens/tok-1", "auth_tokens/tok-2"])
        let source = VercelGeminiEphemeralTokenSource(
            endpointURL: derived,
            store: store,
            dataLoader: loader,
            clock: { Date(timeIntervalSince1970: 1_796_000_000) }
        )

        let first = try await source.ephemeralToken()
        let second = try await source.ephemeralToken()
        #expect(first.value == "auth_tokens/tok-1")
        #expect(second.value == "auth_tokens/tok-2")
        #expect(await loader.requestCount == 2)
        #expect(!String(describing: first).contains("tok-1"))
    }

    @Test("401 from broker maps to authorizationRequired")
    func broker401MapsToAuthorizationRequired() async throws {
        let url = try #require(URL(string: "https://broker.test/api/gemini/ephemeral-token"))
        let validRawToken = Data(repeating: 0x43, count: 32)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let store = StubDeviceAuthStore(token: DeviceAuthorizationToken(
            rawValue: validRawToken
        ))
        let loader = StubGeminiTokenDataLoader(statusCode: 401)
        let source = VercelGeminiEphemeralTokenSource(
            endpointURL: url,
            store: store,
            dataLoader: loader,
            clock: { Date(timeIntervalSince1970: 1_796_000_000) }
        )

        await #expect(throws: VoiceSessionAuthorizationError.authorizationRequired) {
            _ = try await source.ephemeralToken()
        }
    }

    // MARK: - Scheme B Adapter (0 ms local weekly greeting + parallel connect)

    @Test("returning member plays local weekly arrival clip at 0ms before WebSocket connects and enables mic only after both finish")
    func schemeBPlaysLocalWeeklyArrivalImmediatelyWhileConnectingInBackground() async throws {
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: true)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(interactionPolicy: .alwaysInteractive),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesWeeklySummaryTool: true,
            recordedGreeting: greeting,
            now: { now }
        )
        let stream = await adapter.eventUpdates()
        let log = GeminiEventLog()
        let collector = Task { for await event in stream { await log.append(event) } }

        // Start returns immediately (< 10ms) even though transport.connect is still blocked!
        try await adapter.start(
            context: .returningMember,
            direction: .general,
            memberAddress: try VoiceMemberAddress(spokenLabel: "Tony"),
            memoryContext: VoiceMemberMemoryContext(
                highlight: nil,
                arrivalWeeklyMeetingDayCount: 3,
                arrivalEncounterAt: now
            )
        )

        await greeting.waitForPlay()
        #expect(await greeting.playedOpenings == [.weeklyArrival(count: 3)])
        #expect(await waitForCondition { await log.contains(.assistantOutputStarted) })
        #expect(await transport.microphoneHistory.isEmpty)

        // Finish local WAV BEFORE WebSocket finishes connecting: mic still cannot enable yet.
        await greeting.finishPlay()
        #expect(await waitForCondition { await log.contains(.assistantOutputEnded) })
        #expect(await transport.microphoneHistory.isEmpty)
        #expect(await !log.contains(.greetingCompleted))

        // Now WebSocket finishes connecting + setupComplete: mic enables and greetingCompleted fires!
        await transport.releaseConnect()
        #expect(await waitForCondition { await transport.microphoneHistory == [true] })
        #expect(await waitForCondition { await log.contains(.greetingCompleted) })

        await adapter.stop()
        collector.cancel()
        await collector.value
    }

    @Test("returning member eligible for departure plays local weekly departure clip")
    func schemeBPlaysWeeklyDepartureClip() async throws {
        let first = Date(timeIntervalSince1970: 1_796_000_000)
        let now = first.addingTimeInterval(35 * 60)
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(interactionPolicy: .alwaysInteractive),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            recordedGreeting: greeting,
            now: { now }
        )

        try await adapter.start(
            context: .returningMember,
            direction: .general,
            memberAddress: nil,
            memoryContext: VoiceMemberMemoryContext(
                highlight: nil,
                departureWeeklyMeetingDayCount: 2,
                departureFirstMeetingAt: first
            )
        )

        await greeting.waitForPlay()
        #expect(await greeting.playedOpenings == [.weeklyDeparture(count: 2)])
        await greeting.finishPlay()
        #expect(await waitForCondition { await transport.microphoneHistory == [true] })
        await adapter.stop()
    }

    @Test("tool call forwards to Application and sendToolResult sends matching Gemini toolResponse")
    func toolCallRoundTripEncodesFunctionName() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(interactionPolicy: .alwaysInteractive),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesWeeklySummaryTool: true,
            recordedGreeting: greeting
        )
        let toolStream = await adapter.toolCallUpdates()

        try await adapter.start(context: .returningMember)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        #expect(await waitForCondition { await transport.microphoneHistory == [true] })

        let call = VoiceToolCall(callID: "gem-call-1", kind: .getMemberWeeklySummary)
        await transport.emit(.toolCall(call, functionName: "get_member_weekly_summary"))

        var iterator = toolStream.makeAsyncIterator()
        let received = await iterator.next()
        #expect(received == call)

        try await adapter.sendToolResult(
            VoiceToolResult(
                callID: "gem-call-1",
                payload: .exerciseDisclosureCorrected
            )
        )
        let sentResponses = await transport.sentToolResponses
        #expect(sentResponses.count == 1)
        #expect(sentResponses.first?.callID == "gem-call-1")
        #expect(sentResponses.first?.functionName == "get_member_weekly_summary")
        await adapter.stop()
    }

    @Test("stop during local greeting cancels playback and closes transport without enabling mic")
    func stopDuringLocalGreetingCleansUp() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: true)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            recordedGreeting: greeting
        )

        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await adapter.stop()

        #expect(await greeting.stopCount == 1)
        #expect(await transport.microphoneHistory.isEmpty)
    }

    @Test("end_conversation after user interaction plays local goodbye and requests conversation end")
    func endConversationPlaysLocalGoodbye() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(allowsConversationClosing: true),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting
        )
        let stream = await adapter.eventUpdates()
        let log = GeminiEventLog()
        let collector = Task { for await event in stream { await log.append(event) } }

        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        #expect(await waitForCondition { await transport.microphoneHistory == [true] })

        // Simulate a user turn followed by end_conversation tool call
        await transport.emit(.userSpeechStarted)
        await transport.emit(
            .toolCall(
                VoiceToolCall(callID: "close-1", kind: .endConversation),
                functionName: "end_conversation"
            )
        )
        await greeting.waitForGoodbye()
        await greeting.finishGoodbye()

        #expect(await waitForCondition { await log.contains(.conversationEndRequested) })
        #expect(await transport.microphoneHistory == [true, false])
        await adapter.stop()
        collector.cancel()
        await collector.value
    }

    @Test("user speech turn emits userSpeechEnded and responseReady before assistant reply")
    func userTurnEmitsFullLifecycleForCoordinator() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting
        )
        let stream = await adapter.eventUpdates()
        let log = GeminiEventLog()
        let collector = Task { for await event in stream { await log.append(event) } }

        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        #expect(await waitForCondition { await log.contains(.greetingCompleted) })

        await transport.emit(.userSpeechStarted)
        await transport.emit(.userSpeechEnded)
        await transport.emit(.assistantOutputStarted)
        await transport.emit(.assistantOutputEnded)

        #expect(await waitForCondition {
            let events = await log.snapshot()
            guard let startedIdx = events.lastIndex(of: .userSpeechStarted),
                  let endedIdx = events.lastIndex(of: .userSpeechEnded),
                  let readyIdx = events.lastIndex(of: .responseReady),
                  let outStartIdx = events.lastIndex(of: .assistantOutputStarted),
                  let outEndIdx = events.lastIndex(of: .assistantOutputEnded)
            else { return false }
            return startedIdx < endedIdx
                && endedIdx < readyIdx
                && readyIdx < outStartIdx
                && outStartIdx < outEndIdx
        })

        await adapter.stop()
        collector.cancel()
        await collector.value
    }

    @Test("turn completion without audio recovers from thinking back to quiet speaking")
    func turnCompletedWithoutAudioRecoversState() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting
        )
        let stream = await adapter.eventUpdates()
        let log = GeminiEventLog()
        let collector = Task { for await event in stream { await log.append(event) } }

        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        #expect(await waitForCondition { await log.contains(.greetingCompleted) })

        await transport.emit(.userSpeechStarted)
        await transport.emit(.userSpeechEnded)
        await transport.emit(.turnCompletedWithoutAudio)

        #expect(await waitForCondition {
            let events = await log.snapshot()
            guard let endedIdx = events.lastIndex(of: .userSpeechEnded),
                  let readyIdx = events.lastIndex(of: .responseReady),
                  let outEndIdx = events.lastIndex(of: .assistantOutputEnded)
            else { return false }
            return endedIdx < readyIdx && readyIdx < outEndIdx
        })

        await adapter.stop()
        collector.cancel()
        await collector.value
    }

    @Test("setup encodes fast automaticActivityDetection, audioStreamEnd, and BLOCKING enrollment tools")
    func setupEncodesFastVADAndBlockingEnrollmentTools() throws {
        let config = GeminiLiveConfiguration()
        let data = try GeminiLiveWireEncoder.setupMessage(
            configuration: config,
            enablesWeeklySummaryTool: false,
            enablesVisitorEnrollmentTools: true,
            enablesMemberMemoryTool: false
        )
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let setup = try #require(root["setup"] as? [String: Any])

        let realtimeConfig = try #require(setup["realtimeInputConfig"] as? [String: Any])
        let vad = try #require(realtimeConfig["automaticActivityDetection"] as? [String: Any])
        #expect(vad["endOfSpeechSensitivity"] as? String == "END_SENSITIVITY_HIGH")
        #expect(vad["silenceDurationMs"] as? Int == 400)

        let tools = try #require(setup["tools"] as? [[String: Any]])
        let declarations = try #require(tools.first?["functionDeclarations"] as? [[String: Any]])
        let byName = Dictionary(uniqueKeysWithValues: declarations.compactMap { decl -> (String, String)? in
            guard let name = decl["name"] as? String, let behavior = decl["behavior"] as? String else {
                return nil
            }
            return (name, behavior)
        })
        #expect(byName["begin_visitor_enrollment"] == "BLOCKING")
        #expect(byName["complete_visitor_enrollment"] == "BLOCKING")

        let streamEndData = try GeminiLiveWireEncoder.audioStreamEnd()
        let streamEndRoot = try #require(JSONSerialization.jsonObject(with: streamEndData) as? [String: Any])
        let realtimeInput = try #require(streamEndRoot["realtimeInput"] as? [String: Any])
        #expect(realtimeInput["audioStreamEnd"] as? Bool == true)
    }

    @Test("audio send gate drops idle silence, flushes pre-roll on speech, and keeps hangover frames")
    func audioSendGateDropsIdleSilenceAndFlushesPreRoll() {
        var gate = GeminiLiveAudioSendGate(
            speechThresholdRMS: 800,
            preRollFrameCount: 2,
            hangoverFrameCount: 3
        )
        let f1 = Data([1])
        let f2 = Data([2])
        let f3 = Data([3])
        let f4 = Data([4])
        let f5 = Data([5])
        let f6 = Data([6])
        let f7 = Data([7])
        let f8 = Data([8])

        // Idle silence is gated and retained only up to preRollFrameCount.
        #expect(gate.process(f1, rms: 100) == [])
        #expect(gate.process(f2, rms: 150) == [])
        #expect(gate.process(f3, rms: 120) == [])
        #expect(gate.gatedSilenceFrameCount == 3)

        // First speech frame flushes the 2 most recent pre-roll frames plus itself.
        #expect(gate.process(f4, rms: 1200) == [f2, f3, f4])

        // Trailing silence frames stay open through hangover, then gate resumes.
        #expect(gate.process(f5, rms: 100) == [f5])
        #expect(gate.process(f6, rms: 100) == [f6])
        #expect(gate.process(f7, rms: 100) == [f7])
        #expect(gate.process(f8, rms: 100) == [])
        #expect(gate.gatedSilenceFrameCount == 4)
    }

    @Test("setup message honors explicit maxOutputTokens and omits non-positive values")
    func setupMessageHonorsMaxOutputTokens() throws {
        let capped = GeminiLiveConfiguration(maxOutputTokens: 320)
        let cappedData = try GeminiLiveWireEncoder.setupMessage(
            configuration: capped,
            enablesWeeklySummaryTool: false,
            enablesVisitorEnrollmentTools: false,
            enablesMemberMemoryTool: false
        )
        let cappedRoot = try #require(JSONSerialization.jsonObject(with: cappedData) as? [String: Any])
        let cappedSetup = try #require(cappedRoot["setup"] as? [String: Any])
        let cappedGen = try #require(cappedSetup["generationConfig"] as? [String: Any])
        #expect(cappedGen["maxOutputTokens"] as? Int == 320)

        let uncapped = GeminiLiveConfiguration(maxOutputTokens: 0)
        let uncappedData = try GeminiLiveWireEncoder.setupMessage(
            configuration: uncapped,
            enablesWeeklySummaryTool: false,
            enablesVisitorEnrollmentTools: false,
            enablesMemberMemoryTool: false
        )
        let uncappedRoot = try #require(JSONSerialization.jsonObject(with: uncappedData) as? [String: Any])
        let uncappedSetup = try #require(uncappedRoot["setup"] as? [String: Any])
        let uncappedGen = try #require(uncappedSetup["generationConfig"] as? [String: Any])
        #expect(uncappedGen["maxOutputTokens"] == nil)
    }

    @Test("unknown visitor with enrollment enabled plays 0ms visitorEnrollInvite and avoids contradictory greeting instructions")
    func unknownVisitorWithEnrollmentPlaysEnrollInviteClip() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting
        )

        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        #expect(await greeting.playedOpenings == [.visitorEnrollInvite])
        #expect(await waitForCondition { await transport.lastConnectedInstructions != nil })
        let instructions = await transport.lastConnectedInstructions ?? ""
        #expect(instructions.contains("小助手 Lumi"))
        #expect(instructions.contains("提醒重要通知"))
        #expect(instructions.contains("認識我做什麼"))
        #expect(instructions.contains("我可以跟妳認識嗎"))
        #expect(instructions.contains("begin_visitor_enrollment"))
        #expect(instructions.contains("complete_visitor_enrollment"))
        #expect(instructions.contains("太棒了"))
        #expect(instructions.contains("我認識妳囉"))

        await greeting.finishPlay()
        #expect(await waitForCondition { await transport.microphoneHistory == [true] })
        await adapter.stop()
    }

    @Test("prewarm mints one ephemeral token reused by start in alwaysInteractive mode")
    func prewarmReusesEphemeralTokenForStart() async throws {
        let tokenSource = CountingGeminiTokenSource()
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(interactionPolicy: .alwaysInteractive),
            tokenSource: tokenSource,
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            recordedGreeting: greeting
        )

        await adapter.prewarm()
        #expect(await waitForCondition { await tokenSource.requestCount == 1 })

        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        #expect(await waitForCondition { await transport.microphoneHistory == [true] })
        #expect(await tokenSource.requestCount == 1)

        await adapter.stop()
    }

    @Test("end_conversation succeeds after greeting even without loud local RMS speech trigger")
    func endConversationAcceptedAfterGreetingWithoutLocalRMS() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(allowsConversationClosing: true),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting
        )
        let stream = await adapter.eventUpdates()
        let log = GeminiEventLog()
        let collector = Task { for await event in stream { await log.append(event) } }

        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        #expect(await waitForCondition { await transport.microphoneHistory == [true] })

        // No `.userSpeechStarted` emitted (e.g. visitor softly said "掰掰")
        await transport.emit(
            .toolCall(
                VoiceToolCall(callID: "soft-bye", kind: .endConversation),
                functionName: "end_conversation"
            )
        )
        await greeting.waitForGoodbye()
        await greeting.finishGoodbye()

        #expect(await waitForCondition { await log.contains(.conversationEndRequested) })
        await adapter.stop()
        collector.cancel()
        await collector.value
    }

    @Test("default enrollmentOnly policy plays returning member greeting one-way with zero network and zero mic")
    func returningMemberIsOneWayWithZeroNetworkAndZeroMic() async throws {
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        let tokenSource = CountingGeminiTokenSource()
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(),
            tokenSource: tokenSource,
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting,
            now: { now }
        )
        let stream = await adapter.eventUpdates()
        let log = GeminiEventLog()
        let collector = Task { for await event in stream { await log.append(event) } }

        // Prewarm under enrollmentOnly must NOT waste an API token on arrival.
        await adapter.prewarm()
        #expect(await tokenSource.requestCount == 0)

        try await adapter.start(
            context: .returningMember,
            direction: .general,
            memberAddress: try VoiceMemberAddress(spokenLabel: "小美"),
            memoryContext: VoiceMemberMemoryContext(
                highlight: nil,
                arrivalWeeklyMeetingDayCount: 3,
                arrivalEncounterAt: now
            )
        )
        await greeting.waitForPlay()
        #expect(await greeting.playedOpenings == [.weeklyArrival(count: 3)])
        await greeting.finishPlay()

        #expect(await waitForCondition { await log.contains(.greetingCompleted) })
        #expect(await tokenSource.requestCount == 0)
        #expect(await transport.connectCount == 0)
        #expect(await transport.microphoneHistory.isEmpty)

        await adapter.stop()
        collector.cancel()
        await collector.value
    }

    @Test("enrollmentOnly closes live connection and mic after 10s initial silence")
    func enrollmentClosesOnInitialSilenceTimeout() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(
                interactionPolicy: .enrollmentOnly,
                initialSilenceTimeout: .milliseconds(60),
                maxLiveConversationDuration: .seconds(30)
            ),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting
        )

        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        #expect(await waitForCondition { await transport.microphoneHistory == [true] })

        // Visitor says nothing: mic disables and transport closes automatically.
        #expect(await waitForCondition { await transport.closeCount == 1 })
        #expect(await transport.microphoneHistory == [true, false])
        await adapter.stop()
    }

    @Test("enrollmentOnly hard-caps total live conversation duration at configured maximum")
    func enrollmentClosesAtMaxDurationHardCap() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(
                interactionPolicy: .enrollmentOnly,
                initialSilenceTimeout: .seconds(10),
                maxLiveConversationDuration: .milliseconds(80)
            ),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting
        )

        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        #expect(await waitForCondition { await transport.microphoneHistory == [true] })

        // Visitor speaks (cancelling initial silence timeout), but hard cap still fires.
        await transport.emit(.userSpeechStarted)
        #expect(await waitForCondition { await transport.closeCount == 1 })
        #expect(await transport.microphoneHistory == [true, false])
        await adapter.stop()
    }

    @Test("enrollmentOnly auto-closes live connection immediately after enrollment welcome finishes")
    func enrollmentAutoClosesAfterCompletionWelcome() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(
                interactionPolicy: .enrollmentOnly,
                initialSilenceTimeout: .seconds(10),
                maxLiveConversationDuration: .seconds(30)
            ),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting
        )

        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        #expect(await waitForCondition { await transport.microphoneHistory == [true] })

        await transport.emit(.userSpeechStarted)
        await transport.emit(.userSpeechEnded)
        let address = try VoiceMemberAddress(spokenLabel: "小美")
        let call = VoiceToolCall(
            callID: "enroll-complete-1",
            kind: .completeVisitorEnrollment(address)
        )
        await transport.emit(.toolCall(call, functionName: "complete_visitor_enrollment"))

        try await adapter.sendToolResult(
            VoiceToolResult(
                callID: "enroll-complete-1",
                payload: .enrollmentCompleted(address)
            )
        )
        // Still open while Gemini speaks its final welcome sentence
        await transport.emit(.assistantOutputStarted)
        #expect(await transport.closeCount == 0)

        // The moment Gemini finishes welcoming the newly enrolled member, close!
        await transport.emit(.assistantOutputEnded)
        #expect(await waitForCondition { await transport.closeCount == 1 })
        #expect(await transport.microphoneHistory == [true, false])
        await adapter.stop()
    }

    @Test("post-enrollment farewell extends closing timeout once assistant starts speaking so speech is not cut off")
    func postEnrollmentFarewellExtendsTimeoutOnceAssistantStartsSpeaking() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(
                interactionPolicy: .enrollmentOnly,
                initialSilenceTimeout: .seconds(10),
                maxLiveConversationDuration: .seconds(30),
                postEnrollmentClosingTimeout: .milliseconds(80)
            ),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting
        )

        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        #expect(await waitForCondition { await transport.microphoneHistory == [true] })

        let address = try VoiceMemberAddress(spokenLabel: "康妮")
        let call = VoiceToolCall(
            callID: "enroll-complete-farewell",
            kind: .completeVisitorEnrollment(address)
        )
        await transport.emit(.toolCall(call, functionName: "complete_visitor_enrollment"))
        try await adapter.sendToolResult(
            VoiceToolResult(
                callID: "enroll-complete-farewell",
                payload: .enrollmentCompleted(address)
            )
        )

        // Gemini starts speaking before the short pre-speech timeout expires
        await transport.emit(.assistantOutputStarted)
        try await Task.sleep(for: .milliseconds(160))

        // Must NOT be cut off mid-sentence while still speaking
        #expect(await transport.closeCount == 0)

        // Closes cleanly once the farewell finishes playing
        await transport.emit(.assistantOutputEnded)
        #expect(await waitForCondition { await transport.closeCount == 1 })
        await adapter.stop()
    }

    @Test("a failed greeting still hands a new visitor's live conversation off, without enrollment or calendar commit")
    func failedVisitorGreetingStillOpensMicrophone() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: true)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting
        )
        let stream = await adapter.eventUpdates()
        let log = GeminiEventLog()
        let collector = Task { for await event in stream { await log.append(event) } }
        let toolStream = await adapter.toolCallUpdates()
        let toolCalls = Task {
            var count = 0
            for await _ in toolStream { count += 1 }
            return count
        }

        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.failPlay()
        #expect(await waitForCondition { await log.contains(.assistantOutputEnded) })
        #expect(await transport.microphoneHistory.isEmpty)
        await transport.releaseConnect()
        #expect(await waitForCondition { await transport.microphoneHistory == [true] })

        // The visitor never heard the face-feature explanation.
        await transport.emit(.toolCall(
            VoiceToolCall(callID: "unheard-1", kind: .beginVisitorEnrollment),
            functionName: "begin_visitor_enrollment"
        ))
        #expect(await waitForCondition {
            await transport.sentToolResponses.map(\.callID) == ["unheard-1"]
        })
        #expect(await transport.microphoneHistory == [true])
        #expect(await !log.contains(.greetingCompleted))
        #expect(await !log.contains(.failure))

        await adapter.stop()
        #expect(await toolCalls.value == 0)
        collector.cancel()
        await collector.value
    }

    @Test("a failed greeting leaves a returning member quiet")
    func failedMemberGreetingStaysQuiet() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            recordedGreeting: greeting
        )
        let stream = await adapter.eventUpdates()
        let log = GeminiEventLog()
        let collector = Task { for await event in stream { await log.append(event) } }

        try await adapter.start(context: .returningMember)
        await greeting.waitForPlay()
        await greeting.failPlay()

        #expect(await waitForCondition { await log.contains(.failure) })
        #expect(await !log.contains(.greetingCompleted))
        #expect(await transport.connectCount == 0)
        #expect(await transport.microphoneHistory.isEmpty)

        await adapter.stop()
        collector.cancel()
        await collector.value
    }

    @Test("enrollment mutes mic during begin capture and Lumi's name question, re-enabling only after Lumi finishes asking")
    func enrollmentMutesMicDuringBeginCaptureAndNameQuestion() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(
                interactionPolicy: .enrollmentOnly,
                initialSilenceTimeout: .seconds(10),
                maxLiveConversationDuration: .seconds(30)
            ),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting
        )

        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        #expect(await waitForCondition { await transport.microphoneHistory == [true] })

        // Visitor agrees to enroll -> Gemini calls begin_visitor_enrollment
        await transport.emit(.userSpeechStarted)
        await transport.emit(.userSpeechEnded)
        let beginCall = VoiceToolCall(
            callID: "enroll-begin-1",
            kind: .beginVisitorEnrollment
        )
        await transport.emit(.toolCall(beginCall, functionName: "begin_visitor_enrollment"))

        // Mic MUST mute immediately during face capture so premature speech cannot interrupt
        #expect(await waitForCondition { await transport.microphoneHistory == [true, false] })

        // Face capture finishes and tool result is sent to Gemini
        try await adapter.sendToolResult(
            VoiceToolResult(
                callID: "enroll-begin-1",
                payload: .enrollmentSamplesCaptured(3)
            )
        )
        // Mic stays muted while Gemini thinks & asks "我該怎麼稱呼您呢？"
        await transport.emit(.assistantOutputStarted)
        #expect(await transport.microphoneHistory == [true, false])

        // Only AFTER Lumi finishes asking the question does the mic re-open!
        await transport.emit(.assistantOutputEnded)
        #expect(await waitForCondition { await transport.microphoneHistory == [true, false, true] })

        // Visitor says their name -> Gemini calls complete_visitor_enrollment -> mic mutes immediately
        await transport.emit(.userSpeechStarted)
        await transport.emit(.userSpeechEnded)
        let address = try VoiceMemberAddress(spokenLabel: "美玲")
        let completeCall = VoiceToolCall(
            callID: "enroll-complete-2",
            kind: .completeVisitorEnrollment(address)
        )
        await transport.emit(.toolCall(completeCall, functionName: "complete_visitor_enrollment"))
        #expect(await waitForCondition { await transport.microphoneHistory == [true, false, true, false] })

        try await adapter.sendToolResult(
            VoiceToolResult(
                callID: "enroll-complete-2",
                payload: .enrollmentCompleted(address)
            )
        )
        await transport.emit(.assistantOutputStarted)
        await transport.emit(.assistantOutputEnded)
        #expect(await waitForCondition { await transport.closeCount == 1 })
        #expect(await transport.microphoneHistory == [true, false, true, false])
        await adapter.stop()
    }

    @Test("enrollment re-enables mic safely if Gemini completes begin_visitor_enrollment turn without audio")
    func enrollmentUnmutesMicIfGeminiCompletesWithoutAudio() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(
                interactionPolicy: .enrollmentOnly,
                initialSilenceTimeout: .seconds(10),
                maxLiveConversationDuration: .seconds(30)
            ),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting
        )

        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        #expect(await waitForCondition { await transport.microphoneHistory == [true] })

        let beginCall = VoiceToolCall(
            callID: "enroll-begin-silent",
            kind: .beginVisitorEnrollment
        )
        await transport.emit(.toolCall(beginCall, functionName: "begin_visitor_enrollment"))
        #expect(await waitForCondition { await transport.microphoneHistory == [true, false] })

        try await adapter.sendToolResult(
            VoiceToolResult(
                callID: "enroll-begin-silent",
                payload: .enrollmentSamplesCaptured(3)
            )
        )
        await transport.emit(.turnCompletedWithoutAudio)
        #expect(await waitForCondition { await transport.microphoneHistory == [true, false, true] })
        await adapter.stop()
    }

    @Test("buildConfiguration forwards interactionPolicy and cost-control timeouts to transport")
    func forwardsInteractionPolicyAndTimeoutsToTransport() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(
                interactionPolicy: .alwaysInteractive,
                initialSilenceTimeout: .seconds(25),
                maxLiveConversationDuration: .seconds(90),
                postEnrollmentClosingTimeout: .seconds(8)
            ),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            recordedGreeting: greeting
        )

        try await adapter.start(context: .returningMember)
        #expect(await waitForCondition { await transport.connectCount == 1 })

        let connectedConfig = try #require(await transport.lastConnectedConfiguration)
        #expect(connectedConfig.interactionPolicy == .alwaysInteractive)
        #expect(connectedConfig.initialSilenceTimeout == .seconds(25))
        #expect(connectedConfig.maxLiveConversationDuration == .seconds(90))
        #expect(connectedConfig.postEnrollmentClosingTimeout == .seconds(8))

        await greeting.finishPlay()
        await adapter.stop()
    }

    @Test("enrollment completion cancels max-duration timer so farewell is not cut off near the 30 s cap")
    func enrollmentCompletedNearMaxDurationIsNotCutOffByMaxDurationTimer() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(
                interactionPolicy: .enrollmentOnly,
                initialSilenceTimeout: .seconds(10),
                maxLiveConversationDuration: .milliseconds(120),
                postEnrollmentClosingTimeout: .milliseconds(400)
            ),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting
        )

        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        #expect(await waitForCondition { await transport.microphoneHistory == [true] })

        // Finish enrollment shortly before maxLiveConversationDuration would fire.
        try await Task.sleep(for: .milliseconds(50))
        let address = try VoiceMemberAddress(spokenLabel: "小美")
        try await adapter.sendToolResult(
            VoiceToolResult(
                callID: "enroll-near-cap",
                payload: .enrollmentCompleted(address)
            )
        )
        await transport.emit(.assistantOutputStarted)

        // Wait past the original 120 ms maxLiveConversationDuration cap;
        // farewell playback must remain uninterrupted.
        try await Task.sleep(for: .milliseconds(130))
        #expect(await transport.closeCount == 0)

        // Once the farewell finishes naturally, the connection closes.
        await transport.emit(.assistantOutputEnded)
        #expect(await waitForCondition { await transport.closeCount == 1 })
        await adapter.stop()
    }

    @Test("forced quiet close while assistant is speaking emits assistantOutputCleared so coordinator does not stall")
    func forcedQuietCloseDuringAssistantSpeechEmitsAssistantOutputCleared() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: GeminiLiveConfiguration(
                interactionPolicy: .enrollmentOnly,
                initialSilenceTimeout: .seconds(10),
                maxLiveConversationDuration: .milliseconds(80)
            ),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting
        )

        let events = await adapter.eventUpdates()
        let log = GeminiEventLog()
        let consumer = Task {
            for await event in events {
                await log.append(event)
            }
        }
        defer { consumer.cancel() }

        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        #expect(await waitForCondition { await transport.microphoneHistory == [true] })

        // Assistant starts speaking and is still speaking when maxLiveConversationDuration fires.
        await transport.emit(.assistantOutputStarted)
        #expect(await waitForCondition { await transport.closeCount == 1 })
        #expect(await waitForCondition { await log.contains(.assistantOutputCleared) })

        await adapter.stop()
    }
    @Test("local enrollment completion protects farewell while tool response is in flight")
    func farewellDuringSuspendedSend() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: .init(maxLiveConversationDuration: .seconds(2)),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting
        )
        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        try #require(await waitForCondition { await transport.microphoneHistory == [true] })
        let address = try VoiceMemberAddress(spokenLabel: "小美")
        let call = VoiceToolCall(callID: "pending", kind: .completeVisitorEnrollment(address))
        await transport.emit(.toolCall(call, functionName: "complete_visitor_enrollment"))
        try #require(await waitForCondition { await transport.microphoneHistory == [true, false] })
        await transport.suspendToolSend()
        let send = Task {
            try await adapter.sendToolResult(.init(callID: call.callID, payload: .enrollmentCompleted(address)))
        }
        #expect(await waitForCondition { await transport.isSendPending })
        await transport.emit(.assistantOutputStarted)
        await transport.emit(.assistantOutputEnded)
        #expect(await waitForCondition { await transport.closeCount == 1 })
        #expect(await transport.microphoneHistory == [true, false])
        await transport.releaseToolSend()
        _ = await send.result
        await adapter.stop()
    }

    @Test("no farewell audio closes on the pre-speech deadline even if the tool response hangs")
    func stalledEnrollmentSendIsBounded() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: .init(maxLiveConversationDuration: .seconds(2),
                                 postEnrollmentClosingTimeout: .milliseconds(50)),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting
        )
        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        try #require(await waitForCondition { await transport.microphoneHistory == [true] })
        let address = try VoiceMemberAddress(spokenLabel: "小美")
        await transport.suspendToolSend()
        let send = Task {
            try await adapter.sendToolResult(.init(callID: "pending", payload: .enrollmentCompleted(address)))
        }
        #expect(await waitForCondition { await transport.isSendPending })
        #expect(await waitForCondition { await transport.closeCount == 1 })
        await transport.releaseToolSend()
        _ = await send.result
        await adapter.stop()
    }

    @Test("duplicate enrollment completion and repeated audio starts cannot extend the playback deadline")
    func duplicateFarewellEventsCannotExtendDeadline() async throws {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: .init(postEnrollmentClosingTimeout: .seconds(2)),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting,
            postEnrollmentPlaybackTimeout: .milliseconds(80)
        )
        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        try #require(await waitForCondition { await transport.microphoneHistory == [true] })
        let address = try VoiceMemberAddress(spokenLabel: "小美")
        let result = VoiceToolResult(callID: "dup", payload: .enrollmentCompleted(address))
        try await adapter.sendToolResult(result)
        await transport.emit(.assistantOutputStarted)
        for _ in 0 ..< 20 {
            if await transport.closeCount > 0 { break }
            try? await adapter.sendToolResult(result)
            await transport.emit(.assistantOutputStarted)
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await transport.closeCount == 1)
        await adapter.stop()
    }

    /// Commits enrollment while the model's pre-tool speech is still playing.
    private func commitEnrollmentWhileSpeaking(
        closingTimeout: Duration,
        playbackTimeout: Duration
    ) async throws -> (GeminiLiveAdapter, MockGeminiLiveTransport, VoiceToolResult) {
        let transport = MockGeminiLiveTransport(holdConnectUntilReleased: false)
        let greeting = MockGeminiGreetingPlayer()
        let adapter = GeminiLiveAdapter(
            configuration: .init(postEnrollmentClosingTimeout: closingTimeout),
            tokenSource: StubGeminiTokenSource(),
            transportFactory: MockGeminiTransportFactory(transports: [transport]),
            enablesVisitorEnrollmentTools: true,
            recordedGreeting: greeting,
            postEnrollmentPlaybackTimeout: playbackTimeout
        )
        try await adapter.start(context: .visitor)
        await greeting.waitForPlay()
        await greeting.finishPlay()
        try #require(await waitForCondition { await transport.microphoneHistory == [true] })
        let address = try VoiceMemberAddress(spokenLabel: "小美")
        let call = VoiceToolCall(callID: "mid-speech", kind: .completeVisitorEnrollment(address))
        await transport.emit(.assistantOutputStarted)
        await transport.emit(.toolCall(call, functionName: "complete_visitor_enrollment"))
        // The mic mute proves the preceding output start was consumed too.
        try #require(await waitForCondition { await transport.microphoneHistory == [true, false] })
        let result = VoiceToolResult(callID: call.callID, payload: .enrollmentCompleted(address))
        try await adapter.sendToolResult(result)
        return (adapter, transport, result)
    }

    @Test("end of speech already playing at enrollment commit is not mistaken for the farewell")
    func precedingSpeechEndDoesNotCloseBeforeFarewell() async throws {
        let (adapter, transport, _) = try await commitEnrollmentWhileSpeaking(
            closingTimeout: .milliseconds(500), playbackTimeout: .seconds(5)
        )
        await transport.emit(.assistantOutputEnded)
        try await Task.sleep(for: .milliseconds(40))
        #expect(await transport.closeCount == 0)
        await transport.emit(.assistantOutputStarted)
        try await Task.sleep(for: .milliseconds(600))
        #expect(await transport.closeCount == 0)
        await transport.emit(.assistantOutputEnded)
        #expect(await waitForCondition { await transport.closeCount == 1 })
        await adapter.stop()
    }

    @Test("continuous output spanning enrollment commit is not cut at the first-audio deadline")
    func continuousOutputOutlivesFirstAudioDeadline() async throws {
        let (adapter, transport, _) = try await commitEnrollmentWhileSpeaking(
            closingTimeout: .milliseconds(50), playbackTimeout: .seconds(5)
        )
        await transport.emit(.turnCompletedWithoutAudio)
        await transport.emit(.assistantInterrupted)
        await transport.emit(.assistantOutputStarted)
        try await Task.sleep(for: .milliseconds(20))
        #expect(await transport.closeCount == 0)
        await adapter.stop()

        let (second, secondTransport, _) = try await commitEnrollmentWhileSpeaking(
            closingTimeout: .milliseconds(50), playbackTimeout: .seconds(5)
        )
        await secondTransport.emit(.turnCompletedWithoutAudio)
        try await Task.sleep(for: .milliseconds(150))
        #expect(await secondTransport.closeCount == 0)
        await second.stop()
    }

    @Test("preceding speech with no farewell closes on the first-audio deadline")
    func precedingSpeechWithoutFarewellClosesAfterFirstAudioDeadline() async throws {
        let (adapter, transport, _) = try await commitEnrollmentWhileSpeaking(
            closingTimeout: .milliseconds(50), playbackTimeout: .seconds(30)
        )
        await transport.emit(.assistantOutputEnded)
        #expect(await waitForCondition { await transport.closeCount == 1 })
        await adapter.stop()
    }

    @Test("repeated events cannot extend the preceding-speech deadline")
    func repeatedEventsCannotExtendPrecedingSpeechDeadline() async throws {
        let (adapter, transport, result) = try await commitEnrollmentWhileSpeaking(
            closingTimeout: .seconds(30), playbackTimeout: .milliseconds(80)
        )
        for _ in 0 ..< 20 {
            if await transport.closeCount > 0 { break }
            try? await adapter.sendToolResult(result)
            await transport.emit(.assistantOutputStarted)
            await transport.emit(.turnCompletedWithoutAudio)
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await transport.closeCount == 1)
        await adapter.stop()
    }

}

// MARK: - Test Doubles

private actor StubDeviceAuthStore: DeviceAuthorizationStore {
    let token: DeviceAuthorizationToken?
    init(token: DeviceAuthorizationToken?) { self.token = token }
    func load() async throws -> DeviceAuthorizationToken? { token }
    func save(_: DeviceAuthorizationToken) async throws {}
    func remove() async throws {}
}

private actor StubGeminiTokenDataLoader: VercelOpenAIRealtimeClientSecretDataLoader {
    private var tokens: [String]
    private let statusCode: Int
    private(set) var requestCount = 0

    init(tokens: [String] = ["auth_tokens/test"], statusCode: Int = 200) {
        self.tokens = tokens
        self.statusCode = statusCode
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requestCount += 1
        let url = request.url ?? URL(string: "https://broker.test/api/gemini/ephemeral-token")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
        if statusCode != 200 {
            return (Data(#"{"error":{"code":"unauthorized"}}"#.utf8), response)
        }
        let next = tokens.isEmpty ? "auth_tokens/fallback" : tokens.removeFirst()
        let payload = #"{"value":"\#(next)","expiresAt":1796000120}"#
        return (Data(payload.utf8), response)
    }
}

private actor StubGeminiTokenSource: GeminiLiveEphemeralTokenSource {
    func ephemeralToken() async throws -> GeminiLiveEphemeralToken {
        try GeminiLiveEphemeralToken(
            value: "auth_tokens/stub-token",
            expiresAt: Date(timeIntervalSinceNow: 120)
        )
    }
}

private actor CountingGeminiTokenSource: GeminiLiveEphemeralTokenSource {
    private(set) var requestCount = 0

    func ephemeralToken() async throws -> GeminiLiveEphemeralToken {
        requestCount += 1
        return try GeminiLiveEphemeralToken(
            value: "auth_tokens/prewarm-\(requestCount)",
            expiresAt: Date(timeIntervalSinceNow: 120)
        )
    }
}

private actor MockGeminiTransportFactory: GeminiLiveTransportFactory {
    private var transports: [MockGeminiLiveTransport]
    init(transports: [MockGeminiLiveTransport]) { self.transports = transports }
    func makeTransport() async -> any GeminiLiveTransport {
        transports.isEmpty ? MockGeminiLiveTransport(holdConnectUntilReleased: false) : transports.removeFirst()
    }
}

private actor MockGeminiLiveTransport: GeminiLiveTransport {
    struct SentToolResponse: Equatable, Sendable {
        let callID: String
        let functionName: String
    }

    private let stream: AsyncStream<GeminiLiveTransportEvent>
    private let continuation: AsyncStream<GeminiLiveTransportEvent>.Continuation
    private var holdConnectUntilReleased: Bool
    private var sendGate: CheckedContinuation<Void, Never>?
    private var shouldSuspendSend = false
    var isSendPending: Bool { sendGate != nil }
    func suspendToolSend() { shouldSuspendSend = true }
    func releaseToolSend() {
        shouldSuspendSend = false
        sendGate?.resume()
        sendGate = nil
    }
    private var connectGate: CheckedContinuation<Void, Never>?
    private(set) var microphoneHistory: [Bool] = []
    private(set) var sentToolResponses: [SentToolResponse] = []
    private(set) var lastConnectedInstructions: String?
    private(set) var lastConnectedConfiguration: GeminiLiveConfiguration?
    private(set) var connectCount = 0
    private(set) var closeCount = 0

    init(holdConnectUntilReleased: Bool) {
        self.holdConnectUntilReleased = holdConnectUntilReleased
        let pair = AsyncStream<GeminiLiveTransportEvent>.makeStream(
            of: GeminiLiveTransportEvent.self,
            bufferingPolicy: .unbounded
        )
        self.stream = pair.stream
        self.continuation = pair.continuation
    }

    func connect(
        token _: GeminiLiveEphemeralToken,
        configuration: GeminiLiveConfiguration,
        enablesWeeklySummaryTool _: Bool,
        enablesVisitorEnrollmentTools _: Bool,
        enablesMemberMemoryTool _: Bool
    ) async throws {
        connectCount += 1
        lastConnectedInstructions = configuration.instructions
        lastConnectedConfiguration = configuration
        if holdConnectUntilReleased {
            await withCheckedContinuation { continuation in
                connectGate = continuation
            }
            try Task.checkCancellation()
        }
        continuation.yield(.ready)
    }

    func releaseConnect() {
        holdConnectUntilReleased = false
        connectGate?.resume()
        connectGate = nil
    }

    func setMicrophoneEnabled(_ enabled: Bool) async {
        microphoneHistory.append(enabled)
    }

    func sendToolResult(_ result: VoiceToolResult, functionName: String) async throws {
        if shouldSuspendSend {
            await withCheckedContinuation { sendGate = $0 }
        }
        sentToolResponses.append(SentToolResponse(callID: result.callID, functionName: functionName))
    }

    func sendClientPrompt(_: String) async throws {}

    func eventUpdates() async -> AsyncStream<GeminiLiveTransportEvent> {
        stream
    }

    func emit(_ event: GeminiLiveTransportEvent) {
        continuation.yield(event)
    }

    func close() async {
        closeCount += 1
        connectGate?.resume()
        connectGate = nil
        continuation.finish()
    }
}

private actor MockGeminiGreetingPlayer: RecordedGreetingPlayer {
    private(set) var playedOpenings: [RecordedGreetingOpening] = []
    private(set) var stopCount = 0
    private var playContinuation: CheckedContinuation<Void, any Error>?
    private var goodbyeContinuation: CheckedContinuation<Void, any Error>?

    func play(context: VoiceContext) async throws {
        try await play(opening: .standard(context))
    }

    func play(opening: RecordedGreetingOpening) async throws {
        playedOpenings.append(opening)
        try await withCheckedThrowingContinuation { continuation in
            playContinuation = continuation
        }
    }

    func playGoodbye() async throws {
        try await withCheckedThrowingContinuation { continuation in
            goodbyeContinuation = continuation
        }
    }

    func stop() async {
        stopCount += 1
        playContinuation?.resume(throwing: CancellationError())
        playContinuation = nil
        goodbyeContinuation?.resume(throwing: CancellationError())
        goodbyeContinuation = nil
    }

    func waitForPlay() async {
        while playContinuation == nil { await Task.yield() }
    }

    func failPlay() {
        playContinuation?.resume(throwing: RecordedVoicePlaybackError.playbackFailed)
        playContinuation = nil
    }

    func finishPlay() {
        playContinuation?.resume(returning: ())
        playContinuation = nil
    }

    func waitForGoodbye() async {
        while goodbyeContinuation == nil { await Task.yield() }
    }

    func finishGoodbye() {
        goodbyeContinuation?.resume(returning: ())
        goodbyeContinuation = nil
    }
}

private actor GeminiEventLog {
    private var events: [VoiceSessionEvent] = []
    func append(_ event: VoiceSessionEvent) { events.append(event) }
    func contains(_ event: VoiceSessionEvent) -> Bool { events.contains(event) }
    func snapshot() -> [VoiceSessionEvent] { events }
}

private func waitForCondition(_ predicate: @escaping @Sendable () async -> Bool) async -> Bool {
    for _ in 0 ..< 256 {
        if await predicate() { return true }
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(2))
    }
    return false
}
