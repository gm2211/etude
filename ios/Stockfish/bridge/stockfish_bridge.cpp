// C API over Stockfish's UCI loop for running engines inside an app process.
// Relies on sf18-inprocess.patch: per-thread UCI streams (ThreadIO), inherited by every
// thread the engine starts, and fatal errors thrown instead of exiting the process.

#include "stockfish_bridge.h"

#include <pthread.h>

#include <condition_variable>
#include <deque>
#include <exception>
#include <istream>
#include <memory>
#include <mutex>
#include <ostream>
#include <streambuf>
#include <string>

#include "bitboard.h"
#include "misc.h"
#include "position.h"
#include "uci.h"

namespace {

using namespace Stockfish;

// Blocking command queue read by the UCI loop through std::getline. EOF once closed and drained.
class CommandQueue: public std::streambuf {
   public:
    void push(std::string command) {
        {
            std::lock_guard<std::mutex> lock(mutex);
            if (closed)
                return;
            queue.push_back(std::move(command));
        }
        cv.notify_one();
    }

    void close() {
        {
            std::lock_guard<std::mutex> lock(mutex);
            closed = true;
        }
        cv.notify_all();
    }

   protected:
    int_type underflow() override {
        if (gptr() < egptr())
            return traits_type::to_int_type(*gptr());
        std::unique_lock<std::mutex> lock(mutex);
        cv.wait(lock, [this] { return !queue.empty() || closed; });
        if (queue.empty())
            return traits_type::eof();
        current = std::move(queue.front());
        queue.pop_front();
        lock.unlock();
        setg(current.data(), current.data(), current.data() + current.size());
        return traits_type::to_int_type(*gptr());
    }

   private:
    std::mutex              mutex;
    std::condition_variable cv;
    std::deque<std::string> queue;
    std::string             current;
    bool                    closed = false;
};

// Splits everything the engine prints into lines and hands each to the callback.
class LineSink: public std::streambuf {
   public:
    LineSink(sf_line_callback cb, void* ctx) :
        callback(cb),
        context(ctx) {}

    void finish() {
        std::lock_guard<std::mutex> lock(mutex);
        if (!pending.empty())
            emit();
        if (callback)
            callback(context, nullptr);
        callback = nullptr;
    }

   protected:
    int_type overflow(int_type c) override {
        if (traits_type::eq_int_type(c, traits_type::eof()))
            return traits_type::not_eof(c);
        std::lock_guard<std::mutex> lock(mutex);
        put(traits_type::to_char_type(c));
        return c;
    }

    std::streamsize xsputn(const char* s, std::streamsize n) override {
        std::lock_guard<std::mutex> lock(mutex);
        for (std::streamsize i = 0; i < n; ++i)
            put(s[i]);
        return n;
    }

   private:
    void put(char c) {
        if (c == '\n')
            emit();
        else
            pending.push_back(c);
    }

    void emit() {
        if (!pending.empty() && pending.back() == '\r')
            pending.pop_back();
        if (callback)
            callback(context, pending.c_str());
        pending.clear();
    }

    std::mutex       mutex;
    sf_line_callback callback;
    void*            context;
    std::string      pending;
};

std::once_flag tablesOnce;

}  // namespace

struct sf_engine {
    sf_engine(sf_line_callback cb, void* ctx) :
        sink(cb, ctx) {}

    CommandQueue  commands;
    std::istream  in{&commands};
    LineSink      sink;
    std::ostream  out{&sink};
    pthread_t     thread{};
};

namespace {

void* run_engine(void* arg) {
    auto* e = static_cast<sf_engine*>(arg);
    set_thread_io({&e->in, &e->out});
    try
    {
        char  name[] = "stockfish";
        char* argv[] = {name, nullptr};
        auto  uci    = std::make_unique<UCIEngine>(1, argv);
        try
        {
            uci->loop();
        } catch (const EngineFatalError&)
        {
            e->out << "info string Engine stopped after a fatal error" << std::endl;
        }
        // Destroying the engine waits for any running search to end.
    } catch (const EngineFatalError&)
    {
        e->out << "info string Engine stopped after a fatal error" << std::endl;
    } catch (const std::exception& ex)
    {
        e->out << "info string Engine stopped: " << ex.what() << std::endl;
    }
    e->commands.close();
    e->sink.finish();
    set_thread_io({});
    return nullptr;
}

}  // namespace

extern "C" sf_engine_t* sf_engine_create(sf_line_callback on_line, void* ctx) {
    std::call_once(tablesOnce, [] {
        Bitboards::init();
        Position::init();
    });

    auto* e = new sf_engine(on_line, ctx);

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    // Secondary threads get 512 KB by default on Apple platforms; deep searches need more.
    pthread_attr_setstacksize(&attr, 8 * 1024 * 1024);
    const int rc = pthread_create(&e->thread, &attr, run_engine, e);
    pthread_attr_destroy(&attr);
    if (rc != 0)
    {
        delete e;
        return nullptr;
    }
    return e;
}

extern "C" void sf_engine_send(sf_engine_t* e, const char* command) {
    if (!e || !command)
        return;
    std::string line(command);
    if (line.empty() || line.back() != '\n')
        line.push_back('\n');
    e->commands.push(std::move(line));
}

extern "C" void sf_engine_destroy(sf_engine_t* e) {
    if (!e)
        return;
    e->commands.push("quit\n");
    e->commands.close();
    pthread_join(e->thread, nullptr);
    delete e;
}
