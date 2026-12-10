#ifndef STOCKFISH_BRIDGE_H
#define STOCKFISH_BRIDGE_H

// In-process Stockfish engines speaking UCI. Several engines can run at once in one process;
// each has its own command queue and output callback.

#ifdef __cplusplus
extern "C" {
#endif

typedef struct sf_engine sf_engine_t;

/// Called with each output line (no trailing newline), from the engine's own threads, never
/// concurrently for one engine. Called once more with `line == NULL` when the engine's UCI loop
/// has ended (after `quit`, or a fatal error such as a network file that would not load);
/// no call follows that one. It must not block for long: it runs while the engine holds its
/// output lock. No call happens after `sf_engine_destroy` returns.
typedef void (*sf_line_callback)(void* ctx, const char* line);

/// Starts an engine (its UCI loop thread, 8 MB stack). Returns NULL if the thread cannot start.
sf_engine_t* sf_engine_create(sf_line_callback on_line, void* ctx);

/// Queues one UCI command (a trailing newline is optional). Never blocks on the engine.
/// Ignored once the engine's loop has ended.
void sf_engine_send(sf_engine_t* engine, const char* command);

/// Sends `quit`, waits for the loop and any running search to finish, and frees the engine.
/// Safe while a search runs. Never exits the process.
void sf_engine_destroy(sf_engine_t* engine);

#ifdef __cplusplus
}
#endif

#endif
