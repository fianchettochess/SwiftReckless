//
//  RecklessLifetimeGateTests.swift
//  SwiftRecklessTests
//
//  Gates Fianchetto-ixdp.311. The native layer allows one live engine, and
//  rk_create used to fail (init? returned nil) when it overlapped a shutdown
//  still running on another thread; the app papered over it with a sleep-retry.
//  RecklessEngine now takes RecklessLifetimeGate before rk_create and releases
//  it after rk_destroy, so a create WAITS for the shutdown. A real engine cannot
//  start in the stub builds these tests run in, so the gate is tested directly,
//  on its own instance, with a "shutdown" that stays open until the test lets
//  it finish. Nothing here asserts on elapsed time: the test proves the create
//  is parked inside the gate (waitForWaiters) before it checks anything.
//

import Testing
import Foundation
@testable import SwiftReckless

@Suite("RecklessLifetimeGate")
struct RecklessLifetimeGateTests {
    /// A create that overlaps a shutdown still in progress must wait for it,
    /// not fail. Reverting to "no gate" (or releasing before rk_destroy ends)
    /// lets the create run while the shutdown is open, and `createRan` is true
    /// before the shutdown is allowed to finish.
    @Test func createWaitsForAShutdownThatIsStillOpen() {
        let gate = RecklessLifetimeGate()
        #expect(gate.acquire(timeout: 1))  // the live engine

        let createRan = Locked(false)
        let createGotGate = Locked(false)
        let createDone = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            // The second engine's init, started while the first is shutting down.
            createGotGate.value = gate.acquire(timeout: 30)
            createRan.value = true
            gate.release()
            createDone.signal()
        }

        // The create is provably parked in the gate while the shutdown is open.
        #expect(gate.waitForWaiters(1, timeout: 30))
        #expect(createRan.value == false)

        gate.release()  // shutdown() reaches the end of rk_destroy
        createDone.wait()
        #expect(createGotGate.value == true)
    }

    /// A create that waits out its budget returns false and leaves the gate
    /// usable: a failed wait must not leak a hold, or every later engine fails.
    @Test func timedOutAcquireFailsAndDoesNotLeakTheGate() {
        let gate = RecklessLifetimeGate()
        #expect(gate.acquire(timeout: 1))
        #expect(gate.acquire(timeout: 0) == false)
        gate.release()
        #expect(gate.acquire(timeout: 0))  // would be false if the failure had taken the gate
        gate.release()
    }
}

private final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}
