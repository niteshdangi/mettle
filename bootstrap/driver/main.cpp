#include "driver/language_server.h"
#include "driver/options.h"
#include "driver/session.h"
#include <exception>
#include <iostream>
#include <string_view>

int main(int argc, char **argv) {
  if (argc == 2 && (std::string_view(argv[1]) == "--version" ||
                    std::string_view(argv[1]) == "-V")) {
    std::cout << "nylon " NYLON_VERSION
                 "\n";
    return 0;
  }
  if (argc == 2 && (std::string_view(argv[1]) == "--help" ||
                    std::string_view(argv[1]) == "-h")) {
    nylon::driver::usage();
    return 0;
  }
  if (argc >= 2 && std::string_view(argv[1]) == "lsp") {
    int status = nylon::driver::languageServer(argc, argv);
    if (status == 2)
      std::cerr << "nylon: invalid arguments; use --help\n";
    return status;
  }
  try {
    if (argc == 2 && std::string_view(argv[1]) == "serve")
      return nylon::driver::compilationServer(std::cin, std::cout);
    if (argc == 3 && std::string_view(argv[1]) == "serve" &&
        std::string_view(argv[2]) == "--stop")
      return nylon::driver::stopResidentCompilation(nylon::driver::Options{});
    auto options = nylon::driver::options(argc, argv);
    if (!options) {
      std::cerr << "nylon: invalid arguments; use --help\n";
      return 2;
    }
    if (auto status = nylon::driver::residentCompilation(*options, argc, argv))
      return *status;
    options->processExit = true;
    return nylon::driver::run(*options);
  } catch (const std::exception &error) {
    std::cerr << "nylon: error[internal]: " << error.what() << '\n';
    return 1;
  }
}
