// Small Metal compute load generator used to check how the GPU power sensor responds.
// Build: swiftc -O -o /tmp/gpu_load_test gpu_load_test.swift
// Usage: ./gpu_load_test <seconds> [duty 0.0-1.0]
import Foundation
import Metal

let seconds = CommandLine.arguments.count > 1 ? Double(CommandLine.arguments[1]) ?? 20 : 20
let duty = CommandLine.arguments.count > 2 ? min(1.0, max(0.05, Double(CommandLine.arguments[2]) ?? 1.0)) : 1.0
guard let device = MTLCreateSystemDefaultDevice(),
      let queue = device.makeCommandQueue() else {
    print("no Metal device")
    exit(1)
}

let src = """
#include <metal_stdlib>
using namespace metal;
kernel void burn(device float *out [[buffer(0)]], constant uint &n [[buffer(1)]], uint gid [[thread_position_in_grid]]) {
    float x = float(gid % n) * 0.0001f + 1.0f;
    for (int i = 0; i < 4000; i++) {
        x = fma(sin(x), 0.999999f, 0.000001f);
    }
    out[gid] = x;
}
"""
let library = try! device.makeLibrary(source: src, options: nil)
let function = library.makeFunction(name: "burn")!
let pipeline = try! device.makeComputePipelineState(function: function)

let n = 1 << 20
let buffer = device.makeBuffer(length: n * MemoryLayout<Float>.stride, options: .storageModePrivate)!
var nn = UInt32(n)
let nbuf = device.makeBuffer(bytes: &nn, length: 4, options: .storageModeShared)!

let end = Date().addingTimeInterval(seconds)
var iterations = 0
while Date() < end {
    let cmd = queue.makeCommandBuffer()!
    let enc = cmd.makeComputeCommandEncoder()!
    enc.setComputePipelineState(pipeline)
    enc.setBuffer(buffer, offset: 0, index: 0)
    enc.setBuffer(nbuf, offset: 0, index: 1)
    let tg = MTLSize(width: 64, height: 1, depth: 1)
    let grid = MTLSize(width: n, height: 1, depth: 1)
    enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
    enc.endEncoding()
    let started = Date()
    cmd.commit()
    cmd.waitUntilCompleted()
    // Keep the requested duty cycle: busy_time / (busy_time + idle_time) = duty
    if duty < 1.0 {
        let busy = Date().timeIntervalSince(started)
        let idle = busy * (1.0 - duty) / duty
        usleep(useconds_t(max(0, idle) * 1_000_000))
    }
    iterations += 1
}
print("done iterations=\(iterations)")
