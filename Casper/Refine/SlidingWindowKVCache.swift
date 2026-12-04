import MLX
import MLXLMCommon

/// The key-value cache of an attention layer that only looks at its latest tokens, like most of Gemma 4's layers,
/// which can take back the tokens it was given last, as prompt lookup decoding does to drop wrong guesses.
///
/// mlx-swift-lm's `RotatingKVCache` writes each token over the oldest one once it holds a window's worth, so it can't
/// take tokens back once a prompt outgrows the window, and Casper's prompts always do. This cache appends tokens
/// instead, and drops the ones the window no longer needs only when its buffers fill up. Layers attend to the same
/// tokens as with `RotatingKVCache`: each token to itself and the `window - 1` tokens before it.
final class SlidingWindowKVCache: KVCache {
  /// How many more tokens than an update brings the buffers make room for when they're reallocated.
  private static let step = 256

  /// The most tokens a layer attends to, counting the one it reads.
  private let window: Int
  private var keys: MLXArray?
  private var values: MLXArray?
  /// How many tokens the buffers hold, the latest ones read; the rest of the buffers is room for more.
  private var count = 0
  private(set) var offset = 0

  init(window: Int) {
    self.window = window
  }

  var maxSize: Int? { window }

  var isTrimmable: Bool { true }

  func update(keys: MLXArray, values: MLXArray) -> (MLXArray, MLXArray) {
    let added = keys.dim(2)
    // The earlier tokens the new ones attend to.
    let earlier = min(count, window - 1)
    let (keyBuffer, valueBuffer) = buffers(keeping: earlier, roomFor: added, keys: keys, values: values)
    keyBuffer[.ellipsis, count..<(count + added), 0...] = keys
    valueBuffer[.ellipsis, count..<(count + added), 0...] = values
    count += added
    offset += added
    let start = count - added - earlier
    return (keyBuffer[.ellipsis, start..<count, 0...], valueBuffer[.ellipsis, start..<count, 0...])
  }

  /// The buffers, with room for `added` more tokens: the current ones if they have it, and otherwise new ones holding
  /// the latest `kept` tokens, with room for `step` more beyond those.
  private func buffers(keeping kept: Int, roomFor added: Int, keys: MLXArray, values: MLXArray) -> (MLXArray, MLXArray)
  {
    if let oldKeys = self.keys, let oldValues = self.values, count + added <= oldKeys.dim(2) {
      return (oldKeys, oldValues)
    }
    let capacity = kept + added + Self.step
    let newKeys = MLXArray.zeros([keys.dim(0), keys.dim(1), capacity, keys.dim(3)], dtype: keys.dtype)
    let newValues = MLXArray.zeros([values.dim(0), values.dim(1), capacity, values.dim(3)], dtype: values.dtype)
    if let oldKeys = self.keys, let oldValues = self.values, kept > 0 {
      newKeys[.ellipsis, ..<kept, 0...] = oldKeys[.ellipsis, (count - kept)..<count, 0...]
      newValues[.ellipsis, ..<kept, 0...] = oldValues[.ellipsis, (count - kept)..<count, 0...]
    }
    self.keys = newKeys
    self.values = newValues
    count = kept
    return (newKeys, newValues)
  }

  /// The mask for `n` new tokens over the keys `update` returns for them: the earlier tokens, then the new ones.
  func makeMask(n: Int, windowSize: Int?, returnArray: Bool) -> MLXFast.ScaledDotProductAttentionMaskMode {
    // `update` returns a single token at most `window` keys, all of which it attends to.
    guard n > 1 else { return .none }
    let earlier = min(count, window - 1)
    let windowSize = windowSize ?? window
    if returnArray || earlier + n > windowSize {
      return .array(createCausalMask(n: n, offset: earlier, windowSize: windowSize))
    }
    return .causal
  }

  /// Takes back the latest `n` tokens, as far as the tokens kept allow: any of them until the buffers first drop
  /// tokens, and after that the ones past the `window - 1` the next token attends to, which always include every token
  /// of the latest update.
  @discardableResult
  func trim(_ n: Int) -> Int {
    let removable = count == offset ? count : count - min(count, window - 1)
    let trimmed = min(n, removable)
    count -= trimmed
    offset -= trimmed
    return trimmed
  }

  var state: [MLXArray] {
    get {
      guard let keys, let values else { return [] }
      return [keys[.ellipsis, ..<count, 0...], values[.ellipsis, ..<count, 0...]]
    }
    set {
      precondition(newValue.count == 2, "A sliding window cache's state is its keys and values.")
      keys = newValue[0]
      values = newValue[1]
      count = newValue[0].dim(2)
    }
  }

  var metaState: [String] {
    get { [String(offset)] }
    set {
      guard newValue.count == 1, let offset = Int(newValue[0]) else {
        preconditionFailure("A sliding window cache's meta state is its offset.")
      }
      self.offset = offset
    }
  }

  func innerState() -> [MLXArray] {
    [keys, values].compactMap { $0 }
  }

  func copy() -> any KVCache {
    let copy = SlidingWindowKVCache(window: window)
    if !state.isEmpty {
      copy.state = state
    }
    copy.offset = offset
    return copy
  }
}
