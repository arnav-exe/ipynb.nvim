#include "tree_sitter/parser.h"
#include <string.h>

enum TokenType {
  CONTENT_LINE,
  CELL_END,
};

void *tree_sitter_ipynb_external_scanner_create(void) {
  return NULL;
}

void tree_sitter_ipynb_external_scanner_destroy(void *payload) {
}

unsigned tree_sitter_ipynb_external_scanner_serialize(void *payload, char *buffer) {
  return 0;
}

void tree_sitter_ipynb_external_scanner_deserialize(void *payload, const char *buffer, unsigned length) {
}

static void advance(TSLexer *lexer) {
  lexer->advance(lexer, false);
}

// Check if the current line is the end marker: # <</ipynb_nvim>>
static bool check_end_marker(TSLexer *lexer) {
  // Expected: # <</ipynb_nvim>>
  const char *marker = "# <</ipynb_nvim>>";
  for (int i = 0; marker[i] != '\0'; i++) {
    if (lexer->lookahead != (unsigned char)marker[i]) {
      return false;
    }
    advance(lexer);
  }
  return lexer->lookahead == '\n' || lexer->eof(lexer);
}

bool tree_sitter_ipynb_external_scanner_scan(void *payload, TSLexer *lexer, const bool *valid_symbols) {
  // No token starts at the end of the file. Ask eof(): lookahead is also 0 for a NUL in the text.
  if (lexer->eof(lexer)) {
    return false;
  }

  // Only once per line, because it moves on while it compares
  if (check_end_marker(lexer)) {
    if (!valid_symbols[CELL_END]) {
      return false;
    }
    // Optionally consume newline
    if (lexer->lookahead == '\n') {
      advance(lexer);
    }
    lexer->result_symbol = CELL_END;
    return true;
  }

  // Content line: any line that is not an end marker
  if (valid_symbols[CONTENT_LINE]) {
    // Consume until newline (including empty lines within cells)
    while (lexer->lookahead != '\n' && !lexer->eof(lexer)) {
      advance(lexer);
    }

    // Consume the newline
    if (lexer->lookahead == '\n') {
      advance(lexer);
      lexer->result_symbol = CONTENT_LINE;
      return true;
    }

    // Handle EOF without trailing newline - only if we consumed something
    if (lexer->eof(lexer)) {
      lexer->result_symbol = CONTENT_LINE;
      return true;
    }
  }

  return false;
}