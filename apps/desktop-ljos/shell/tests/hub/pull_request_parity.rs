//! Which links in the conversation are pull requests, and what the pull
//! request thread dialog reads from a pasted reference (ported from
//! desktop-qt's tst_PullRequestLinks.cpp and tst_PullRequestReference.cpp):
//! the path shape each host alone uses, GitHub's "#123" autolinks as
//! candidates, the project that can read a link (never a lookalike host's),
//! and the links, checkout commands and numbers a reference may be.

use hal_c2_shell::controllers::pull_request_thread::parse_reference;
use hal_c2_shell::thread_view::pull_requests::{
    claim, open_on_host_label, page_of, parse, project_for,
};
use serde_json::json;

#[test]
fn each_host_is_parsed_by_the_path_it_alone_uses() {
    let cases = [
        (
            "https://github.com/Acme/Shop/pull/42/files",
            "github",
            "github.com",
            "acme/shop",
            42,
        ),
        (
            "https://github.example.com/acme/shop/pull/7",
            "github",
            "github.example.com",
            "acme/shop",
            7,
        ),
        (
            "https://gitlab.com/acme/tools/shop/-/merge_requests/3",
            "gitlab",
            "gitlab.com",
            "acme/tools/shop",
            3,
        ),
        (
            "https://code.acme.test/acme/shop/-/merge_requests/3",
            "gitlab",
            "code.acme.test",
            "acme/shop",
            3,
        ),
        (
            "http://git.acme.test:3000/acme/shop/pulls/5",
            "forgejo",
            "git.acme.test:3000",
            "acme/shop",
            5,
        ),
        (
            "https://bitbucket.org/acme/shop/pull-requests/9",
            "bitbucket",
            "bitbucket.org",
            "acme/shop",
            9,
        ),
        (
            "https://dev.azure.com/acme/web/_git/shop/pullrequest/11",
            "azure-devops",
            "dev.azure.com",
            "acme/web/_git/shop",
            11,
        ),
    ];
    for (url, provider, host, repository, number) in cases {
        let (target, found) = parse(url).unwrap_or_else(|| panic!("{url} names a pull request"));
        assert_eq!(found, provider, "{url}");
        assert_eq!(target.host, host, "{url}");
        assert_eq!(target.repository, repository, "{url}");
        assert_eq!(target.number, number, "{url}");
        assert_eq!(target.url, url, "{url}");
    }
}

#[test]
fn nothing_is_claimed_that_cannot_be_sure() {
    for url in [
        "https://github.com/acme/shop/commit/0a1b2c3",
        "https://github.com/acme/shop",
        "https://github.com/acme/shop/pull/abc",
        "https://github.com/acme/shop/pull/0",
        "https://gitlab.com/acme/shop/-/snippets/12",
        "https://blog.example.test/2026/updates/pull/3",
        "https://example.test/acme/shop/pull-requests/3",
        "mailto:ada@example.test",
        "javascript:alert(1)",
    ] {
        assert!(parse(url).is_none(), "{url} is not parsed");
        assert!(claim(url).is_none(), "{url} is not claimed");
    }
}

#[test]
fn an_issue_autolink_is_a_candidate_for_the_pull_request_page() {
    let target = claim("https://github.com/acme/shop/issues/42#top").expect("a candidate");
    assert_eq!(target.url, "https://github.com/acme/shop/pull/42");
    assert_eq!(
        (
            target.host.as_str(),
            target.repository.as_str(),
            target.number
        ),
        ("github.com", "acme/shop", 42)
    );
    assert!(parse("https://github.com/acme/shop/issues/42").is_none());
    assert!(claim("https://gitlab.com/acme/shop/issues/42").is_none());
}

#[test]
fn the_project_that_reads_a_link_is_never_a_lookalikes() {
    let key = |id: &str, canonical: &str| {
        json!({"id": id, "repositoryIdentity": {"canonicalKey": canonical}})
            .as_object()
            .cloned()
            .unwrap()
    };
    let projects = [
        key("other", "github.com/acme/other"),
        key("shop", "github.com/acme/shop"),
        key("azure", "acme.visualstudio.com/web/_git/shop"),
    ];
    let projects: Vec<&_> = projects.iter().collect();
    let of = |url: &str, any_host: bool| {
        project_for(&projects, &claim(url).expect("a claimed link"), any_host)
    };
    assert_eq!(of("https://github.com/acme/shop/pull/42", false), "shop");
    assert_eq!(of("https://github.com/someone/else/pull/1", false), "");
    assert_eq!(of("https://github.com/someone/else/pull/1", true), "other");
    // Two hosts stay apart, and a lookalike reads as nobody's.
    assert_eq!(of("https://github.example.com/acme/shop/pull/42", true), "");
    assert_eq!(
        of("https://github.com.evil.test/acme/shop/pull/42", true),
        ""
    );
    // Azure DevOps however it is addressed, and only by its own repository.
    assert_eq!(
        of(
            "https://dev.azure.com/acme/web/_git/shop/pullrequest/3",
            true
        ),
        "azure"
    );
    assert_eq!(
        of(
            "https://dev.azure.com/acme/web/_git/cart/pullrequest/3",
            true
        ),
        ""
    );
}

#[test]
fn the_user_lands_on_a_named_host_and_pages_come_from_the_host_alone() {
    assert_eq!(open_on_host_label("azure-devops"), "Open on Azure DevOps");
    assert_eq!(open_on_host_label("gitlab"), "Open on GitLab");
    assert_eq!(open_on_host_label("gitea"), "Open on host");
    assert_eq!(
        page_of("gitlab.com", "acme/shop", 3),
        "https://gitlab.com/acme/shop/-/merge_requests/3"
    );
    assert_eq!(
        page_of("github.com", "acme/shop", 3),
        "https://github.com/acme/shop/pull/3"
    );
}

#[test]
fn a_reference_is_read_from_links_and_checkout_commands() {
    let cases = [
        ("42", "42"),
        (" #42 ", "42"),
        (
            "https://github.com/acme/shop/pull/42/files",
            "https://github.com/acme/shop/pull/42/files",
        ),
        (
            "https://gitlab.com/acme/shop/-/merge_requests/7",
            "https://gitlab.com/acme/shop/-/merge_requests/7",
        ),
        (
            "https://gitlab.acme.test/group/sub/shop/-/merge_requests/7",
            "https://gitlab.acme.test/group/sub/shop/-/merge_requests/7",
        ),
        (
            "https://codeberg.org/acme/shop/pulls/7",
            "https://codeberg.org/acme/shop/pulls/7",
        ),
        (
            "https://dev.azure.com/acme/shop/_git/web/pullrequest/7",
            "https://dev.azure.com/acme/shop/_git/web/pullrequest/7",
        ),
        (
            "https://acme.visualstudio.com/shop/_git/web/pullrequest/7",
            "https://acme.visualstudio.com/shop/_git/web/pullrequest/7",
        ),
        ("gh pr checkout 7", "7"),
        (
            "gh pr checkout https://github.com/acme/shop/pull/7",
            "https://github.com/acme/shop/pull/7",
        ),
        ("glab mr checkout 7", "7"),
        ("tea pr checkout 7", "7"),
        ("tea pulls checkout #7", "7"),
        ("az repos pr checkout --id 7", "7"),
        ("az repos pr checkout --org x --id=7", "7"),
        ("az repos pr checkout -i 7", "7"),
    ];
    for (input, reference) in cases {
        assert_eq!(
            parse_reference(input).as_deref(),
            Some(reference),
            "{input:?}"
        );
    }
}

#[test]
fn text_naming_no_pull_request_is_refused() {
    for input in [
        "  ",
        "see the tax change",
        "https://github.com/acme/shop/commit/0a1b2c3",
        "https://github.com.evil.test/acme/shop/pull/42",
        "http://github.com/acme/shop/pull/42",
        "gh pr checkout",
        "gh pr checkout tax",
    ] {
        assert_eq!(parse_reference(input), None::<String>, "{input:?}");
    }
}
