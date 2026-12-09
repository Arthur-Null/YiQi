#pragma once
#include <rime_api.h>
#include <functional>
#include <string>

// C2: Restore the raw composition without replaying key bindings or auto-commit.
inline bool QiSwitchSchema(RimeApi* api, RimeSessionId session,
                            const std::function<bool(const std::string&)>& persist) {
  if (!RIME_API_AVAILABLE(api, set_input)) return false;
  RIME_STRUCT(RimeStatus, status);
  if (!api->get_status(session, &status)) return false;
  const std::string previous = status.schema_id;
  api->free_status(&status);
  if (previous != "rime_frost" && previous != "rime_frost_double_pinyin_flypy") return false;
  const std::string next = previous == "rime_frost"
      ? "rime_frost_double_pinyin_flypy" : "rime_frost";
  const char* input = api->get_input(session);
  const std::string pending = input ? input : "";
  const size_t caret = api->get_caret_pos(session);
  const auto restore = [&]() {
    const bool ok = api->select_schema(session, previous.c_str()) &&
                    api->set_input(session, pending.c_str());
    api->set_caret_pos(session, caret);
    return ok;
  };
  if (!api->select_schema(session, next.c_str())) return false;
  if (!api->set_input(session, pending.c_str())) { restore(); return false; }
  api->set_caret_pos(session, caret);
  if (!persist(next)) { restore(); return false; }
  return true;
}
