// tdlib_port: an Erlang port program that multiplexes many TDLib clients
// (td_json_client API) over one OS process.
//
// Framing: every message in both directions is a {packet, 4} frame
// (4-byte big-endian length followed by the body).
//
// BEAM -> port:
//   <<1, Ref:32>>                       create a client; replied with <<1, Ref:32, ClientId:32>>
//   <<2, ClientId:32, Json/binary>>     td_send(ClientId, Json)
//   <<3, Ref:32, Json/binary>>          td_execute(Json); replied with <<3, Ref:32, Result/binary>>
//
// port -> BEAM:
//   <<0, ClientId:32, Json/binary>>     a td_receive result (response or update)
//   <<1, Ref:32, ClientId:32>>          reply to create
//   <<2, ProtocolVersion:32>>           hello, sent once at startup
//   <<3, Ref:32, Json/binary>>          reply to execute (empty body when TDLib returned null)
//
// When stdin is closed (the BEAM closed the port or died) every client that is
// still open is asked to close, and the program exits once all of them have
// reported authorizationStateClosed or after a timeout.
//
// SPDX-License-Identifier: MIT

#include <td/telegram/td_json_client.h>

#include <atomic>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <csignal>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <set>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

#include <unistd.h>

namespace {

constexpr std::uint32_t kProtocolVersion = 1;
constexpr std::uint32_t kMaxFrame = 64u * 1024u * 1024u;

std::mutex out_mutex;
std::atomic<bool> out_broken{false};

std::mutex clients_mutex;
std::condition_variable clients_cv;
std::set<int> open_clients;

std::atomic<bool> stopping{false};

void put_u32(std::string &buf, std::uint32_t v) {
  buf.push_back(static_cast<char>((v >> 24) & 0xff));
  buf.push_back(static_cast<char>((v >> 16) & 0xff));
  buf.push_back(static_cast<char>((v >> 8) & 0xff));
  buf.push_back(static_cast<char>(v & 0xff));
}

std::uint32_t get_u32(const unsigned char *p) {
  return (static_cast<std::uint32_t>(p[0]) << 24) | (static_cast<std::uint32_t>(p[1]) << 16) |
         (static_cast<std::uint32_t>(p[2]) << 8) | static_cast<std::uint32_t>(p[3]);
}

bool write_all(int fd, const char *data, std::size_t size) {
  while (size > 0) {
    ssize_t n = ::write(fd, data, size);
    if (n < 0) {
      if (errno == EINTR) {
        continue;
      }
      return false;
    }
    data += n;
    size -= static_cast<std::size_t>(n);
  }
  return true;
}

bool read_all(int fd, unsigned char *data, std::size_t size) {
  while (size > 0) {
    ssize_t n = ::read(fd, data, size);
    if (n == 0) {
      return false;
    }
    if (n < 0) {
      if (errno == EINTR) {
        continue;
      }
      return false;
    }
    data += n;
    size -= static_cast<std::size_t>(n);
  }
  return true;
}

// Writes one frame: header (tag + u32) followed by an optional payload.
void send_frame(unsigned char tag, std::uint32_t word, const char *payload, std::size_t payload_size,
                bool has_word2 = false, std::uint32_t word2 = 0) {
  if (out_broken.load()) {
    return;
  }
  std::string head;
  std::size_t body = 1 + 4 + (has_word2 ? 4 : 0) + payload_size;
  head.reserve(4 + 1 + 8);
  put_u32(head, static_cast<std::uint32_t>(body));
  head.push_back(static_cast<char>(tag));
  put_u32(head, word);
  if (has_word2) {
    put_u32(head, word2);
  }
  std::lock_guard<std::mutex> lock(out_mutex);
  if (!write_all(STDOUT_FILENO, head.data(), head.size()) ||
      (payload_size > 0 && !write_all(STDOUT_FILENO, payload, payload_size))) {
    out_broken.store(true);
  }
}

// TDLib appends "@client_id" as the last field of every object returned by td_receive.
int extract_client_id(const char *json, std::size_t len) {
  static const char kKey[] = "\"@client_id\":";
  std::string_view view(json, len);
  std::size_t pos = view.rfind(kKey);
  if (pos == std::string_view::npos) {
    return 0;
  }
  pos += sizeof(kKey) - 1;
  long value = 0;
  bool any = false;
  while (pos < len && json[pos] >= '0' && json[pos] <= '9') {
    value = value * 10 + (json[pos] - '0');
    any = true;
    pos++;
  }
  return any ? static_cast<int>(value) : 0;
}

bool is_closed_update(const char *json) {
  return std::strstr(json, "\"@type\":\"updateAuthorizationState\"") != nullptr &&
         std::strstr(json, "\"authorizationStateClosed\"") != nullptr;
}

void receive_loop() {
  while (true) {
    const char *result = td_receive(1.0);
    if (result == nullptr) {
      if (stopping.load()) {
        std::lock_guard<std::mutex> lock(clients_mutex);
        if (open_clients.empty()) {
          return;
        }
      }
      continue;
    }
    std::size_t len = std::strlen(result);
    int client_id = extract_client_id(result, len);
    bool closed = client_id != 0 && is_closed_update(result);
    send_frame(0, static_cast<std::uint32_t>(client_id), result, len);
    if (closed) {
      std::lock_guard<std::mutex> lock(clients_mutex);
      open_clients.erase(client_id);
      clients_cv.notify_all();
    }
  }
}

int parse_verbosity(int argc, char **argv) {
  for (int i = 1; i + 1 < argc; i++) {
    if (std::strcmp(argv[i], "--verbosity") == 0) {
      return std::atoi(argv[i + 1]);
    }
  }
  return 1;
}

double parse_close_timeout(int argc, char **argv) {
  for (int i = 1; i + 1 < argc; i++) {
    if (std::strcmp(argv[i], "--close-timeout") == 0) {
      return std::atof(argv[i + 1]);
    }
  }
  return 10.0;
}

}  // namespace

int main(int argc, char **argv) {
  std::signal(SIGPIPE, SIG_IGN);

  std::string verbosity = "{\"@type\":\"setLogVerbosityLevel\",\"new_verbosity_level\":" +
                          std::to_string(parse_verbosity(argc, argv)) + "}";
  td_execute(verbosity.c_str());
  double close_timeout = parse_close_timeout(argc, argv);

  send_frame(2, kProtocolVersion, nullptr, 0);

  std::thread receiver(receive_loop);

  std::vector<unsigned char> buf;
  unsigned char len_buf[4];
  while (read_all(STDIN_FILENO, len_buf, 4)) {
    std::uint32_t len = get_u32(len_buf);
    if (len < 5 || len > kMaxFrame) {
      break;
    }
    buf.resize(len + 1);
    if (!read_all(STDIN_FILENO, buf.data(), len)) {
      break;
    }
    buf[len] = 0;  // NUL-terminate the JSON payload
    unsigned char tag = buf[0];
    std::uint32_t word = get_u32(buf.data() + 1);
    const char *payload = reinterpret_cast<const char *>(buf.data() + 5);

    switch (tag) {
      case 1: {
        int client_id = td_create_client_id();
        {
          std::lock_guard<std::mutex> lock(clients_mutex);
          open_clients.insert(client_id);
        }
        send_frame(1, word, nullptr, 0, true, static_cast<std::uint32_t>(client_id));
        break;
      }
      case 2:
        td_send(static_cast<int>(word), payload);
        break;
      case 3: {
        const char *result = td_execute(payload);
        send_frame(3, word, result, result == nullptr ? 0 : std::strlen(result));
        break;
      }
      default:
        break;
    }
  }

  // The BEAM side is gone: close every client so TDLib flushes its databases.
  std::vector<int> to_close;
  {
    std::lock_guard<std::mutex> lock(clients_mutex);
    to_close.assign(open_clients.begin(), open_clients.end());
  }
  for (int client_id : to_close) {
    td_send(client_id, "{\"@type\":\"close\"}");
  }
  {
    std::unique_lock<std::mutex> lock(clients_mutex);
    clients_cv.wait_for(lock, std::chrono::duration<double>(close_timeout),
                        [] { return open_clients.empty(); });
    open_clients.clear();
  }
  stopping.store(true);
  receiver.join();
  return 0;
}
