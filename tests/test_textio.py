from readalong.textio import sanitize_for_tts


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
