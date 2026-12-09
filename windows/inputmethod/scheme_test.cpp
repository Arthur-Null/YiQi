// C2: Exercise the production scheme-switch helper with a real Rime engine.
#include "QiSchemeSwitch.h"
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>

static void require(bool condition, const char* message) {
  if (!condition) throw std::runtime_error(message);
}
int main(int argc, char** argv) {
  if (argc != 3) return 2;
  RimeApi* api = rime_get_api();
  try {
    RIME_STRUCT(RimeTraits, traits);
    const std::string staging = std::string(argv[2]) + "/build";
    traits.shared_data_dir = argv[1];
    traits.user_data_dir = argv[2];
    traits.staging_dir = staging.c_str();
    traits.app_name = "rime.yiqi.scheme.test";
    traits.min_log_level = 2;
    api->setup(&traits);
    api->initialize(&traits);
    if (api->start_maintenance(True)) api->join_maintenance_thread();
    const auto session = api->create_session();
    require(session != 0, "no Rime session");
    require(api->select_schema(session, "rime_frost"), "cannot select quanpin");
    const auto schema = [&]() {
      char result[128] = {};
      require(api->get_current_schema(session, result, sizeof(result)), "cannot read schema");
      return std::string(result);
    };
    const auto persist = [&](const std::string& next) {
      std::ofstream out(std::filesystem::path(argv[2]) / "qi_schema.txt");
      out << next << " test\n";
      out.close();
      return bool(out);
    };
    for (const auto& pending : {std::string("zhongguo"), std::string("ni'hao"), std::string("nihc")}) {
      require(api->set_input(session, pending.c_str()), "cannot set pending input");
      api->set_caret_pos(session, 2);
      const auto before = schema();
      require(QiSwitchSchema(api, session, persist), "scheme switch failed");
      require(schema() != before, "schema did not change");
      require(std::string(api->get_input(session)) == pending, "raw input changed");
      require(api->get_caret_pos(session) == 2, "caret moved");
      RIME_STRUCT(RimeCommit, commit);
      const bool committed = api->get_commit(session, &commit);
      if (committed) api->free_commit(&commit);
      require(!committed, "switch committed text");
      const auto current = schema();
      require(!QiSwitchSchema(api, session, [](const std::string&) { return false; }),
              "failed persistence reported success");
      require(schema() == current, "failed persistence did not restore schema");
      require(std::string(api->get_input(session)) == pending, "rollback lost raw input");
      require(api->get_caret_pos(session) == 2, "rollback lost caret");
    }
    api->destroy_session(session);
    api->finalize();
    std::cout << "C2: real Rime scheme switch, raw input/caret and rollback passed\n";
    return 0;
  } catch (const std::exception& error) {
    std::cerr << error.what() << '\n';
    api->finalize();
    return 1;
  }
}
