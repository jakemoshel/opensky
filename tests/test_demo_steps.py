"""Steps that need no model: arXiv, a post on X, two windows side by side."""
import asyncio
from urllib.parse import parse_qs, urlsplit

import pytest

from skydrift.fastpath import FastPath, paper_pick
from skydrift.router import route_utterance

DIA = "Dia"


def lines(text, app=DIA, fp=None):
    res = (fp or FastPath()).match(text, app=app)
    return [c.raw for c in res.commands] if res else None


@pytest.mark.parametrize("said", [
    "open arxiv", "Open archive.", "open arxiv.org", "open archive.org", "open archive dot org", "go to the archive from Cornell University",
    "open archive.org from Cornell University", "open Cornell's arXiv", "pull up arxiv"])
def test_arxiv_opens_however_it_is_heard(said):
    assert lines(said) == ['open_url "https://arxiv.org"']


def test_the_internet_archive_is_another_site():
    assert "arxiv" not in str(lines("open internet archive"))
    assert "arxiv" not in str(lines("open the archive folder"))


@pytest.mark.parametrize("said,query", [
    ("search arxiv for always-on agents", '"always-on agents"'),
    ("search for papers on always on agents", '"always on agents"'),
    ("find me some papers about always on agents on archive", '"always on agents"'),
    ("open archive and search for always on agents", '"always on agents"'),
    ("open arxiv and then search for papers on always on agents", '"always on agents"'),
    ("search archive for speculative decoding with draft models", "speculative decoding with draft models"),
    ("search for papers on transformers", "transformers")])
def test_a_paper_search_goes_straight_to_the_results(said, query):
    (line,) = lines(said)
    url = urlsplit(line.split('"')[1])
    assert url.netloc == "arxiv.org" and url.path == "/search/"
    assert parse_qs(url.query, keep_blank_values=True) == {"query": [query], "searchtype": ["all"], "order": [""]}


@pytest.mark.parametrize("said", ["find the papers on my desk", "search for papers on agents and open the second one", "look for papers for this"])
def test_other_paper_requests_go_to_the_planner(said):
    assert lines(said) is None


@pytest.mark.parametrize("said,n", [("open the first paper", 0), ("Open the second one in HTML.", 1), ("show me the third result", 2), ("click on the first paper", 0),
                                    ("open the paper", None), ("open the first email", None)])
def test_which_paper(said, n):
    assert paper_pick(said) == n


def post(line):
    url = urlsplit(line.split('"')[1])
    assert (url.netloc, url.path) == ("x.com", "/intent/post")
    return parse_qs(url.query)["text"][0]


@pytest.mark.parametrize("said", [
    "tweet hey, I am tweeting from Sam's Mac", "Open Twitter and tweet, hey, I am tweeting from Sam's Mac.",
    "post on X saying hey, I am tweeting from Sam's Mac", "make a tweet that says hey, I am tweeting from Sam's Mac",
    'open X and post a tweet saying "hey, I am tweeting from Sam\'s Mac"', "Open Twitter and tweet that hey, I am tweeting from Sam's Mac"])
def test_a_tweet_is_filled_in_and_not_sent(said):
    (line,) = lines(said)
    assert post(line) == "Hey, I am tweeting from Sam's Mac"


@pytest.mark.parametrize("said", ["tweet about my launch", "tweet this", "post on X that", "tweet a joke about cats"])
def test_words_that_still_have_to_be_written_go_to_the_planner(said):
    assert lines(said) is None


def test_post_it_sends_only_a_post_that_was_just_filled_in():
    now = [0.0]
    fp = FastPath(clock=lambda: now[0])
    assert lines("post it", fp=fp) is None
    lines("tweet hello from my Mac", fp=fp)
    assert lines("post it", fp=fp) == ["press cmd+return"]
    assert lines("post it", fp=fp) is None  # once
    lines("tweet hello from my Mac", fp=fp)
    now[0] = 500
    assert lines("post it", fp=fp) is None


@pytest.mark.parametrize("said", [
    "split the window and open Excalidraw", "split this tab and open Excalidraw", "Split the screen in half and open excalibur on the right side",
    "split this tab from the top right add button and open Excalidraw", "Can you split this tab and then open Excalidraw?",
    "open a split tab with Excalidraw", "open a split tab in my Arc browser and open Excalidraw", "open Excalidraw in a split view",
    "open excalidraw.com beside this", "open Excalidraw next to this page", "Open Excalidraw side by side"])
@pytest.mark.parametrize("app", ["Dia", "Arc"])
def test_a_browser_with_a_split_view_uses_it(said, app):
    assert lines(said, app=app) == ['open_beside "https://excalidraw.com"']


def test_split_puts_a_new_window_on_the_right():
    assert lines("split the window and open Excalidraw", app="Google Chrome") == [
        "tile left", "press cmd+n", "wait 500", 'open_url "https://excalidraw.com"', "wait 500", "tile right"]
    assert lines("split this tab and explain it") is None
    assert lines("split the screen with youtube", app="Notes") == [
        "tile left", "wait 500", 'open_url "https://www.youtube.com"', "wait 500", "tile right"]
    assert lines("split the bill with Sam") is None


@pytest.mark.parametrize("said", ["search for papers on always on agents", "open the first paper", "tweet hello from my Mac", "split the window and open Excalidraw"])
def test_they_stay_commands_while_a_text_field_has_focus(said):
    d = asyncio.run(route_utterance(said, fastpath=FastPath(), app_name=DIA, focused_is_text=True, focused_role="AXTextField"))
    assert d.mode == "shortcut", d


T3 = "T3 Code (Beta)"


@pytest.mark.parametrize("said", [
    f"open a new thread in {T3} and ask it how to find new issues in this project",
    f"Open {T3}, start a new thread, and ask how to find new issues in this project.",
    f"start a new chat in {T3} and type how to find new issues in this project"])
def test_a_new_thread_is_opened_and_asked(said):
    assert lines(said) == [f'open_app "{T3}"', "wait 700", "press cmd+n", "wait 500", 'type "How to find new issues in this project"', "press return"]


def test_a_new_thread_without_a_question():
    assert lines("open a new thread in T3 Code") == ['open_app "T3 Code"', "wait 700", "press cmd+n"]


@pytest.mark.parametrize("said", ["open a new thread in Slack and ask Sam for the file", "open a new thread in T3 Code and ask it about this page",
                                  "open the thread in T3 Code"])
def test_other_threads_go_to_the_planner(said):
    assert lines(said) is None


@pytest.mark.parametrize("said", ["show me my new PRs in vLLM", "show my pull requests in VLLM", "open my PRs on vllm", "show me my open PRs in the vLLM repo"])
def test_my_pull_requests_open_at_once(said):
    assert lines(said) == ['open_url "https://github.com/vllm-project/vllm/pulls/@me"']


@pytest.mark.parametrize("said", ["show me my PRs in some-repo", "how many of my PRs are open in vLLM", "show me my PRs in vLLM and open the first one"])
def test_other_pull_request_questions_go_to_the_planner(said):
    assert lines(said) is None
