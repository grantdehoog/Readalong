from readalong.textio import normalize_text, sanitize_for_tts


def test_strips_markup_and_preamble_keeps_prose() -> None:
    text = (
        'Here is the prepared passage:\n\n'
        '<voice name="Narrator">He woke at dawn.</voice>\n'
        '<break time="500ms"/>\n'
        'The sea was calm'
    )
    out = sanitize_for_tts(text)
    assert "<" not in out and ">" not in out
    assert "prepared passage" not in out.lower()
    assert "He woke at dawn." in out
    assert out.endswith(".")


def test_drops_symbol_lines_and_collapses_blank_runs() -> None:
    out = sanitize_for_tts("First line.\n\n\n\n* * *\n\nSecond line.")
    assert "* * *" not in out
    assert "\n\n\n" not in out
    assert out == "First line.\n\nSecond line."


def test_normalizes_spaced_ellipsis() -> None:
    assert sanitize_for_tts("He paused . . . then spoke.") == "He paused... then spoke."


def test_forces_terminal_punctuation() -> None:
    assert sanitize_for_tts("A sentence that just stops").endswith(".")
    # already-terminated text is untouched at the end
    assert sanitize_for_tts('She said, "Go."').endswith('"')


def test_never_returns_empty() -> None:
    assert sanitize_for_tts("*** --- ###").strip() != ""
    assert sanitize_for_tts("real words here").strip() != ""


def test_keep_tags_mode_preserves_markup() -> None:
    text = '<voice name="A">Hi.</voice>'
    assert "<voice" in sanitize_for_tts(text, keep_tags=True)


def test_sanitize_empty_input_returns_empty() -> None:
    assert sanitize_for_tts("") == ""


def test_sanitize_strips_zero_width_chars() -> None:
    out = sanitize_for_tts("He said​ hi.")
    assert "​" not in out
    assert "He said hi." in out


def test_sanitize_collapses_space_before_punctuation() -> None:
    assert sanitize_for_tts("Wait , what ?") == "Wait, what?"


def test_sanitize_does_not_add_period_after_quote() -> None:
    assert sanitize_for_tts('She said, "Run."') == 'She said, "Run."'


# --- normalize_text ----------------------------------------------------------

def test_normalize_text_newlines_and_whitespace() -> None:
    assert normalize_text("a\r\nb\r\nc") == "a\nb\nc"
    assert normalize_text("a\n\n\n\n\nb") == "a\n\nb"
    assert normalize_text("a    b") == "a b"
    assert normalize_text("a\t\t\tb") == "a b"


def test_normalize_text_dehyphenates_linebreak() -> None:
    assert normalize_text("exam-\nple") == "example"
    # a real hyphenated compound across a line is also joined (conservative: letters only)
    assert normalize_text("Mans-\nfield Park") == "Mansfield Park"


def test_normalize_text_strips_trailing_space_before_newline() -> None:
    assert normalize_text("line one   \nline two") == "line one\nline two"


def test_normalize_text_strips_outer_whitespace() -> None:
    assert normalize_text("\n\n  hello world  \n\n") == "hello world"
