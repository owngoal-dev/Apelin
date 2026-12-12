// tree-sitter-make 1.1.1 ships an ABI 15 parser, which this runtime refuses. src/ is regenerated in a clone at 70613f3d:
//   npx --yes tree-sitter-cli@0.24.7 generate --abi 14 src/grammar.json
// then src/parser.c and src/tree_sitter/ are copied here (0.24.7 is the last CLI whose own ABI is 14).

#include <TreeSitter.h>

#ifdef __cplusplus
extern "C" {
#endif

const TSLanguage *tree_sitter_make(void);

#ifdef __cplusplus
}
#endif
