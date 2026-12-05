import Foundation
import MLX

/// MLX's pool of freed GPU buffers, which it keeps for reuse instead of returning their memory to macOS.
///
/// The pool keeps at most the stored limit and returns the rest to macOS as buffers are freed. Releasing the pool after
/// each transcription and refine returns that memory too, and the next one takes slightly longer, since it gets fresh
/// memory from macOS instead of reusing buffers. Releasing only frees buffers no array uses, so a persona's cached
/// prompt survives it.
enum BufferCache {
  /// The `UserDefaults` key for the most memory the pool keeps, in megabytes.
  static let limitStorageKey = "bufferCacheLimit"
  /// The choices for the most memory the pool keeps, in megabytes.
  static let limitChoices = [256, 512, 1_024, 2_048, 4_096, 8_192]
  /// The most memory the pool keeps unless changed, in megabytes: about what one refine allocates and frees, so the
  /// next one reuses most of it.
  ///
  /// MLX's default is its whole memory limit, more than the Mac's RAM. Many buffers are sized for one transcript's
  /// length and rarely fit the next, so without a limit the pool grows by up to a gigabyte with each dictation.
  static let defaultLimit = 1_024

  /// The `UserDefaults` key for whether the pool is released after each transcription and refine, off unless turned on.
  static let releaseStorageKey = "releasesBufferCache"

  /// The stored most memory the pool keeps, in megabytes, or the default if it's missing or not one of the choices.
  static var storedLimit: Int {
    guard let stored = UserDefaults.standard.object(forKey: limitStorageKey) as? Int, limitChoices.contains(stored)
    else { return defaultLimit }
    return stored
  }

  static var isReleaseEnabled: Bool {
    UserDefaults.standard.bool(forKey: releaseStorageKey)
  }

  /// Caps the pool at the stored limit, trimming a larger pool as buffers are next freed.
  static func applyLimit() {
    MLX.Memory.cacheLimit = storedLimit * 1_048_576
  }

  /// Returns the pool's memory to macOS, if the user turned that on.
  static func releaseIfEnabled() {
    guard isReleaseEnabled else { return }
    MLX.Memory.clearCache()
  }
}
