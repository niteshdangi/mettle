#include "diagnostics/codes.h"
#include "driver/language_server.h"
#include "driver/options.h"
#include "driver/session.h"
#include <exception>
#include <iostream>
#include <string_view>

int main(int argc, char **argv) {
  if (argc >= 2 && std::string_view(argv[1]) == "--explain") {
    if (argc == 3) {
      if (auto explanation = nylon::catalogExplanation(argv[2]); !explanation.empty()) {
        std::cout << argv[2] << "\n" << explanation << "\n";
        return 0;
      }
      std::cerr << "nylon: unknown diagnostic code '" << argv[2] << "'\n";
    } else {
      std::cerr << "usage: nylon --explain CODE\n";
    }
    return 2;
  }
  if (argc == 2 && (std::string_view(argv[1]) == "--version" ||
                    std::string_view(argv[1]) == "-V")) {
    std::cout << "nylon " NYLON_VERSION "\n";
    return 0;
  }
  if (argc == 2 && (std::string_view(argv[1]) == "--help" ||
                    std::string_view(argv[1]) == "-h")) {
    nylon::driver::usage();
    return 0;
  }
  if (argc == 3 && (std::string_view(argv[2]) == "--help" ||
                    std::string_view(argv[2]) == "-h")) {
    if (std::string_view(argv[1]) == "run") {
      std::cout << R"(Usage: nylon run [INPUT] [options] [-- ARGS...]
Build and run an executable. Arguments after -- go to the program.
INPUT is a .ny file or package directory. It defaults to the current package.
  --profile debug|release   Select the build profile
  --target TRIPLE           Select the target platform
  --entry NAME              Select a package entry
  --features a,b            Enable package features
  --locked | --offline | --frozen   Control dependency resolution
Example: nylon run hello.ny -- Alice
)";
      return 0;
    }
    if (std::string_view(argv[1]) == "build") {
      std::cout << R"(Usage: nylon build [INPUT] [options]
  -o FILE                   Write the artifact to FILE
  --emit KIND               executable, object, llvm, ir, static, shared or package
  --entryless               Skip entry selection for non-executable output
INPUT is a .ny file or package directory. It defaults to the current package.
  --profile debug|release   Select the build profile
  --target TRIPLE           Select the target platform
  --entry NAME              Select a package entry
  --features a,b            Enable package features
  --locked | --offline | --frozen   Control dependency resolution
Example: nylon build hello.ny -o hello
)";
      return 0;
    }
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
    std::cerr << "nylon: error[internal]: " << error.what() << " ["
              << nylon::catalogCode("internal", error.what()) << "]\n";
    return 1;
  }
}
