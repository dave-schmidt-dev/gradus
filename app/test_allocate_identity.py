from __future__ import annotations

import hashlib
import json
from pathlib import Path

import pytest
from _asc_api import ASCOutcome, PermanentASCError
from allocate_identity import (
    IdentityAllocationError,
    _remote_semver,
    assign_build_to_internal_group,
    ensure_ios_app_group_distribution_profile,
    ensure_widget_distribution_profile,
    find_ios_testflight_build,
    inspect_testflight_build_app,
    list_app_builds,
    list_app_records,
    list_beta_groups,
    main,
    make_proof,
    read_marketing_version,
    read_testflight_build,
    write_proof,
)


class FixtureClient:
    def __init__(self, responses):
        self.responses = iter(responses)
        self.paths = []

    def request(self, method, path):
        assert method == "GET"
        self.paths.append(path)
        return next(self.responses)


class MutationFixtureClient(FixtureClient):
    def __init__(self, responses):
        super().__init__(responses)
        self.methods = []
        self.bodies = []

    def request(self, method, path, body=None, *, idempotent=None):
        self.methods.append(method)
        self.paths.append(path)
        self.bodies.append(body)
        return next(self.responses)


def _project(tmp_path: Path, version: str = "1.6.7") -> Path:
    path = tmp_path / "project.yml"
    path.write_text(
        f'name: Gradus\ntargets:\n  GradusiOS:\n    settings:\n      MARKETING_VERSION: "{version}"\n',
        encoding="utf-8",
    )
    return path


def _responses():
    return [
        {"data": [{"id": "app-1", "attributes": {"bundleId": "com.zerodelta.gradus.ios"}}]},
        {
            "data": [
                {
                    "id": "build-7",
                    "attributes": {"version": "7", "processingState": "VALID"},
                    "relationships": {"preReleaseVersion": {"data": {"id": "pre-167"}}},
                },
                {
                    "id": "build-6",
                    "attributes": {"version": "6", "processingState": "VALID"},
                    "relationships": {"preReleaseVersion": {"data": {"id": "pre-166"}}},
                },
            ],
            "included": [
                {
                    "type": "preReleaseVersions",
                    "id": "pre-167",
                    "attributes": {"version": "1.6.7", "platform": "IOS"},
                },
                {
                    "type": "preReleaseVersions",
                    "id": "pre-166",
                    "attributes": {"version": "1.6.6", "platform": "IOS"},
                },
            ],
            "links": {"next": None},
        },
    ]


def test_make_proof_reads_fixed_app_and_build_bindings_without_persisting_response(tmp_path):
    client = FixtureClient(_responses())
    proof = make_proof(
        client,
        product="gradus-ios",
        marketing_version=read_marketing_version(_project(tmp_path)),
        observed_at="2026-08-13T12:00:00Z",
    )

    assert set(proof) == {
        "proofVersion",
        "operationClass",
        "result",
        "marketingVersion",
        "buildNumber",
        "responseSha256",
        "productKey",
        "remoteHighestMarketingVersion",
        "remoteHighestBuildNumber",
        "observedAt",
    }
    assert proof["operationClass"] == "identityAllocation"
    assert proof["result"] == "passed"
    assert proof["marketingVersion"] == "1.6.7"
    assert proof["buildNumber"] == 8
    assert proof["remoteHighestMarketingVersion"] == "1.6.7"
    assert proof["remoteHighestBuildNumber"] == 7
    assert len(proof["responseSha256"]) == 64
    assert "Bearer" not in json.dumps(proof)
    assert len(client.paths) == 2


def test_unsupported_product_and_unbound_response_fail_closed(tmp_path):
    with pytest.raises(IdentityAllocationError, match="product-unsupported"):
        make_proof(FixtureClient([]), product="other", marketing_version="1.6.7")

    responses = _responses()
    responses[1]["data"][0]["relationships"] = {}
    with pytest.raises(IdentityAllocationError, match="build-prerelease-binding-invalid"):
        make_proof(FixtureClient(responses), product="gradus-ios", marketing_version="1.6.7")


def test_remote_abbreviated_version_is_normalized_but_extra_components_fail_closed():
    assert _remote_semver("1.6") == (1, 6, 0)
    assert _remote_semver("1") == (1, 0, 0)
    with pytest.raises(IdentityAllocationError, match="components-4"):
        _remote_semver("1.6.7.1")


def test_write_proof_is_fixed_and_does_not_overwrite(tmp_path):
    destination = tmp_path / ".release-state/evidence/allocate-identity.json"
    proof = {"proofVersion": "1.0.0", "operationClass": "identityAllocation"}
    write_proof(destination, proof)
    assert json.loads(destination.read_text(encoding="utf-8")) == proof
    assert destination.stat().st_mode & 0o777 == 0o400
    with pytest.raises(IdentityAllocationError, match="identity-proof-already-exists"):
        write_proof(destination, proof)

    assert json.loads(destination.read_text(encoding="utf-8")) == proof
    assert destination.stat().st_mode & 0o777 == 0o400


def test_identity_cli_remains_backward_compatible(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    project_dir = tmp_path / "app"
    project_dir.mkdir(parents=True, exist_ok=True)
    _project(project_dir)

    monkeypatch.chdir(tmp_path)
    monkeypatch.setattr("allocate_identity.make_token_provider", lambda: None)
    monkeypatch.setattr("allocate_identity.ASCClient", lambda provider: FixtureClient(_responses()))

    status = main(["--product", "gradus-ios"])
    assert status == 0

    evidence_file = tmp_path / ".release-state" / "evidence" / "allocate-identity.json"
    assert evidence_file.is_file()
    proof = json.loads(evidence_file.read_text(encoding="utf-8"))
    assert proof["result"] == "passed"
    assert proof["productKey"] == "gradus-ios"
    assert proof["marketingVersion"] == "1.6.7"
    assert proof["buildNumber"] == 8


def test_widget_profile_creation_uses_the_fixed_extension_identity(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    content = "cHJvZmlsZQ=="
    client = MutationFixtureClient(
        [
            {
                "data": [
                    {
                        "type": "bundleIds",
                        "id": "widget-bundle",
                        "attributes": {"identifier": "com.zerodelta.gradus.ios.widget"},
                    }
                ]
            },
            {
                "data": {
                    "type": "bundleIds",
                    "id": "widget-bundle",
                    "attributes": {"identifier": "com.zerodelta.gradus.ios.widget"},
                }
            },
            {
                "data": [
                    {"type": "certificates", "id": "certificate-other"},
                    {"type": "certificates", "id": "certificate-1"},
                ]
            },
            {"data": {"attributes": {"certificateContent": "b3RoZXI="}}},
            {
                "data": {
                    "attributes": {"certificateContent": "Y2VydGlmaWNhdGUtZm9yLWdyYWR1cy1maXh0dXJl"}
                }
            },
            {"data": []},
            {"data": {"attributes": {"profileContent": content}}},
        ]
    )
    monkeypatch.setattr(
        "allocate_identity.DISTRIBUTION_CERTIFICATE_SHA1",
        hashlib.sha1(b"certificate-for-gradus-fixture").hexdigest().upper(),
    )

    receipt = ensure_widget_distribution_profile(client, tmp_path)

    assert receipt == {
        "bundleId": "com.zerodelta.gradus.ios.widget",
        "created": True,
        "profileFilename": "gradus-widget-app-store.provisionprofile",
    }
    assert (tmp_path / receipt["profileFilename"]).read_bytes() == b"profile"
    assert client.methods == ["GET", "GET", "GET", "GET", "GET", "GET", "POST"]
    assert client.paths[-1] == "/profiles"
    assert client.bodies[-1]["data"]["relationships"]["bundleId"]["data"] == {
        "type": "bundleIds",
        "id": "widget-bundle",
    }


def test_ios_app_group_profile_replaces_only_the_named_main_profile(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    client = MutationFixtureClient(
        [
            {
                "data": [
                    {
                        "type": "bundleIds",
                        "id": "ios-bundle",
                    }
                ]
            },
            {
                "data": {
                    "type": "bundleIds",
                    "id": "ios-bundle",
                    "attributes": {"identifier": "com.zerodelta.gradus.ios"},
                }
            },
            {"data": [{"type": "certificates", "id": "certificate-1"}]},
            {
                "data": {
                    "attributes": {"certificateContent": "Y2VydGlmaWNhdGUtZm9yLWdyYWR1cy1maXh0dXJl"}
                }
            },
            {"data": []},
            {"data": {"attributes": {"profileContent": "cHJvZmlsZQ=="}}},
        ]
    )
    monkeypatch.setattr(
        "allocate_identity.DISTRIBUTION_CERTIFICATE_SHA1",
        hashlib.sha1(b"certificate-for-gradus-fixture").hexdigest().upper(),
    )

    receipt = ensure_ios_app_group_distribution_profile(client, tmp_path)

    assert receipt == {
        "bundleId": "com.zerodelta.gradus.ios",
        "created": True,
        "profileFilename": "gradus-ios-app-store.provisionprofile",
    }
    assert (tmp_path / receipt["profileFilename"]).read_bytes() == b"profile"
    assert client.bodies[-1]["data"]["attributes"]["name"] == (
        "Gradus iOS App Store App Group (API-created)"
    )


def test_find_ios_testflight_build_binds_the_number_to_the_fixed_app() -> None:
    client = FixtureClient(
        [
            {"data": [{"id": "app-1", "attributes": {"bundleId": "com.zerodelta.gradus.ios"}}]},
            {
                "data": [
                    {
                        "id": "build-39",
                        "attributes": {
                            "version": "39",
                            "processingState": "VALID",
                            "buildAudienceType": "INTERNAL_ONLY",
                        },
                    }
                ]
            },
        ]
    )
    assert find_ios_testflight_build(client, "39") == [
        {
            "buildId": "build-39",
            "buildNumber": "39",
            "processingState": "VALID",
            "distributionAudience": "INTERNAL_ONLY",
        }
    ]


def test_find_ios_testflight_build_names_the_marketing_version_behind_the_number() -> None:
    client = FixtureClient(
        [
            {"data": [{"id": "app-1", "attributes": {"bundleId": "com.zerodelta.gradus.ios"}}]},
            {
                "data": [
                    {
                        "id": "build-12",
                        "attributes": {
                            "version": "12",
                            "processingState": "VALID",
                            "buildAudienceType": "INTERNAL_ONLY",
                        },
                        "relationships": {"preReleaseVersion": {"data": {"id": "train-190"}}},
                    }
                ],
                "included": [
                    {
                        "type": "preReleaseVersions",
                        "id": "train-190",
                        "attributes": {"version": "1.9.0", "platform": "IOS"},
                    }
                ],
            },
        ]
    )
    assert find_ios_testflight_build(client, "12") == [
        {
            "buildId": "build-12",
            "buildNumber": "12",
            "processingState": "VALID",
            "distributionAudience": "INTERNAL_ONLY",
            "marketingVersion": "1.9.0",
            "platform": "IOS",
        }
    ]


def test_find_ios_testflight_build_rejects_a_dangling_version_linkage() -> None:
    client = FixtureClient(
        [
            {"data": [{"id": "app-1", "attributes": {"bundleId": "com.zerodelta.gradus.ios"}}]},
            {
                "data": [
                    {
                        "id": "build-12",
                        "attributes": {
                            "version": "12",
                            "processingState": "VALID",
                            "buildAudienceType": "INTERNAL_ONLY",
                        },
                        "relationships": {"preReleaseVersion": {"data": {"id": "train-190"}}},
                    }
                ],
                "included": [],
            },
        ]
    )
    with pytest.raises(IdentityAllocationError, match="build-response-invalid"):
        find_ios_testflight_build(client, "12")


def test_read_testflight_build_reports_upload_date_and_train() -> None:
    """Provenance needs the upload date: a linkage alone cannot date a build."""
    client = FixtureClient(
        [
            {
                "data": {
                    "id": "build-61",
                    "attributes": {
                        "version": "61",
                        "processingState": "VALID",
                        "buildAudienceType": "INTERNAL_ONLY",
                        "uploadedDate": "2026-08-27T16:40:49-07:00",
                        "expired": False,
                    },
                    "relationships": {"preReleaseVersion": {"data": {"id": "train-190"}}},
                },
                "included": [
                    {
                        "type": "preReleaseVersions",
                        "id": "train-190",
                        "attributes": {"version": "1.9.0", "platform": "IOS"},
                    }
                ],
            }
        ]
    )
    assert read_testflight_build(client, "build-61") == {
        "buildId": "build-61",
        "buildNumber": "61",
        "processingState": "VALID",
        "distributionAudience": "INTERNAL_ONLY",
        "uploadedDate": "2026-08-27T16:40:49-07:00",
        "expired": "false",
        "marketingVersion": "1.9.0",
        "platform": "IOS",
    }


def test_read_testflight_build_rejects_a_build_missing_its_upload_date() -> None:
    client = FixtureClient(
        [
            {
                "data": {
                    "id": "build-61",
                    "attributes": {
                        "version": "61",
                        "processingState": "VALID",
                        "buildAudienceType": "INTERNAL_ONLY",
                    },
                }
            }
        ]
    )
    with pytest.raises(IdentityAllocationError, match="build-response-invalid"):
        read_testflight_build(client, "build-61")


def test_read_testflight_build_alone_is_a_recognised_action(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr("allocate_identity.make_token_provider", lambda: None)
    monkeypatch.setattr(
        "allocate_identity.ASCClient",
        lambda provider: FixtureClient(
            [
                {
                    "data": {
                        "id": "build-61",
                        "attributes": {
                            "version": "61",
                            "processingState": "VALID",
                            "buildAudienceType": "INTERNAL_ONLY",
                            "uploadedDate": "2026-08-27T16:40:49-07:00",
                        },
                    }
                }
            ]
        ),
    )
    assert main(["--read-testflight-build", "build-61"]) == 0


def test_inspect_testflight_build_app_returns_only_fixed_app_membership() -> None:
    client = FixtureClient(
        [
            {"data": [{"id": "app-1", "attributes": {"bundleId": "com.zerodelta.gradus.ios"}}]},
            {"data": {"id": "app-2", "attributes": {"bundleId": "com.zerodelta.gradus"}}},
        ]
    )
    assert inspect_testflight_build_app(client, "build-39") == {
        "buildAppPresent": True,
        "belongsToGradusiOS": False,
        "bundleId": "com.zerodelta.gradus",
    }


def test_assign_build_to_internal_group_reads_before_adding() -> None:
    client = MutationFixtureClient(
        [
            {"data": [{"id": "app-1", "attributes": {"bundleId": "com.zerodelta.gradus.ios"}}]},
            {
                "data": [
                    {
                        "type": "betaGroups",
                        "id": "group-1",
                        "attributes": {"isInternalGroup": True, "hasAccessToAllBuilds": False},
                    }
                ]
            },
            {"data": []},
            None,
        ]
    )
    assert assign_build_to_internal_group(client, build_id="build-1", group_id="group-1") == {
        "buildId": "build-1",
        "assignment": "assigned",
    }
    assert client.methods == ["GET", "GET", "GET", "POST"]
    assert client.paths[-1] == "/betaGroups/group-1/relationships/builds"
    assert client.bodies[-1] == {"data": [{"type": "builds", "id": "build-1"}]}


def test_assign_build_to_internal_group_skips_relationship_mutation_for_all_builds_group() -> None:
    client = MutationFixtureClient(
        [
            {"data": [{"id": "app-1", "attributes": {"bundleId": "com.zerodelta.gradus.ios"}}]},
            {
                "data": [
                    {
                        "type": "betaGroups",
                        "id": "group-1",
                        "attributes": {"isInternalGroup": True, "hasAccessToAllBuilds": True},
                    }
                ]
            },
        ]
    )
    assert assign_build_to_internal_group(client, build_id="build-1", group_id="group-1") == {
        "buildId": "build-1",
        "assignment": "allBuildsAccess",
    }
    assert client.methods == ["GET", "GET"]


def test_assign_build_to_internal_group_reports_the_denied_phase_without_response_content() -> None:
    class DeniedClient:
        def request(self, *_args, **_kwargs):
            raise PermanentASCError(ASCOutcome(None, "http_403", False, 403))

    with pytest.raises(IdentityAllocationError, match="testflight-assignment-app-lookup-http_403"):
        assign_build_to_internal_group(DeniedClient(), build_id="build-1", group_id="group-1")


def test_cli_rejects_conflicting_and_missing_arguments() -> None:
    # Conflicting arguments
    assert main(["--product", "gradus-ios", "--list-app-records"]) == 1
    # Missing arguments
    assert main([]) == 1


def test_list_app_records_names_every_record_and_its_bundle_id() -> None:
    """Two Gradus records exist, and only the bundle ID tells them apart."""
    client = FixtureClient(
        [
            {
                "data": [
                    {
                        "type": "apps",
                        "id": "6797299170",
                        "attributes": {
                            "bundleId": "com.zerodelta.gradus.ios",
                            "name": "Gradus AI",
                            "sku": "gradus-ios",
                        },
                    },
                    {
                        "type": "apps",
                        "id": "6804252324",
                        "attributes": {
                            "bundleId": "com.zerodelta.gradus.mac",
                            "name": "GradusMac",
                            "sku": "gradus-mac",
                        },
                    },
                ]
            }
        ]
    )
    assert list_app_records(client) == [
        {
            "id": "6797299170",
            "bundleId": "com.zerodelta.gradus.ios",
            "name": "Gradus AI",
            "sku": "gradus-ios",
        },
        {
            "id": "6804252324",
            "bundleId": "com.zerodelta.gradus.mac",
            "name": "GradusMac",
            "sku": "gradus-mac",
        },
    ]


def test_list_app_records_rejects_a_repeated_record_id() -> None:
    """A duplicated id would make the record set ambiguous to read."""
    client = FixtureClient(
        [
            {
                "data": [
                    {
                        "type": "apps",
                        "id": "6797299170",
                        "attributes": {"bundleId": "a", "name": "b", "sku": "c"},
                    },
                    {
                        "type": "apps",
                        "id": "6797299170",
                        "attributes": {"bundleId": "d", "name": "e", "sku": "f"},
                    },
                ]
            }
        ]
    )
    with pytest.raises(IdentityAllocationError, match="apps-response-ambiguous"):
        list_app_records(client)


def test_list_app_records_alone_is_a_recognised_action(
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    """The flag must dispatch on its own rather than fall through to the guard."""
    monkeypatch.setattr("allocate_identity.make_token_provider", lambda: None)
    monkeypatch.setattr(
        "allocate_identity.ASCClient",
        lambda provider: FixtureClient(
            [
                {
                    "data": [
                        {
                            "type": "apps",
                            "id": "6804252324",
                            "attributes": {
                                "bundleId": "com.zerodelta.gradus.mac",
                                "name": "GradusMac",
                                "sku": "gradus-mac",
                            },
                        }
                    ]
                }
            ]
        ),
    )
    assert main(["--list-app-records"]) == 0
    assert json.loads(capsys.readouterr().out) == [
        {
            "id": "6804252324",
            "bundleId": "com.zerodelta.gradus.mac",
            "name": "GradusMac",
            "sku": "gradus-mac",
        }
    ]


def test_list_beta_groups_reports_whether_builds_need_explicit_assignment() -> None:
    """hasAccessToAllBuilds decides whether an upload alone reaches a tester."""
    client = FixtureClient(
        [
            {
                "data": [
                    {
                        "type": "betaGroups",
                        "id": "d550d192",
                        "attributes": {
                            "name": "Internal Testers",
                            "isInternalGroup": True,
                            "hasAccessToAllBuilds": False,
                        },
                    }
                ]
            }
        ]
    )
    assert list_beta_groups(client, "6797299170") == [
        {
            "id": "d550d192",
            "name": "Internal Testers",
            "isInternalGroup": "true",
            "hasAccessToAllBuilds": "false",
        }
    ]
    assert client.paths[0].startswith("/apps/6797299170/betaGroups?")


def test_list_beta_groups_rejects_a_mistyped_access_flag() -> None:
    """A string where a bool belongs would silently read as truthy."""
    client = FixtureClient(
        [
            {
                "data": [
                    {
                        "type": "betaGroups",
                        "id": "d550d192",
                        "attributes": {
                            "name": "Internal Testers",
                            "isInternalGroup": True,
                            "hasAccessToAllBuilds": "false",
                        },
                    }
                ]
            }
        ]
    )
    with pytest.raises(IdentityAllocationError, match="beta-groups-response-invalid"):
        list_beta_groups(client, "6797299170")


def test_list_beta_groups_reports_an_app_record_with_no_tester_route() -> None:
    """An empty group list is the exact state that stranded build 61."""
    client = FixtureClient([{"data": []}])
    assert list_beta_groups(client, "6804252324") == []


def test_list_app_builds_names_the_marketing_version_of_each_build() -> None:
    """Choosing a free build number needs the record's own numbering, not the project file."""
    client = FixtureClient(
        [
            {
                "data": [
                    {
                        "type": "builds",
                        "id": "build-23",
                        "attributes": {
                            "version": "23",
                            "processingState": "VALID",
                            "buildAudienceType": "INTERNAL_ONLY",
                            "uploadedDate": "2026-08-21T08:26:34-07:00",
                        },
                        "relationships": {
                            "preReleaseVersion": {"data": {"id": "train-182"}},
                        },
                    }
                ],
                "included": [
                    {
                        "type": "preReleaseVersions",
                        "id": "train-182",
                        "attributes": {"version": "1.8.2", "platform": "IOS"},
                    }
                ],
            }
        ]
    )
    assert list_app_builds(client, "6797299170") == [
        {
            "buildId": "build-23",
            "buildNumber": "23",
            "processingState": "VALID",
            "distributionAudience": "INTERNAL_ONLY",
            "uploadedDate": "2026-08-21T08:26:34-07:00",
            "marketingVersion": "1.8.2",
            "platform": "IOS",
        }
    ]


def test_list_app_builds_rejects_a_dangling_version_linkage() -> None:
    """A build naming a train absent from `included` must not report a blank version."""
    client = FixtureClient(
        [
            {
                "data": [
                    {
                        "type": "builds",
                        "id": "build-23",
                        "attributes": {
                            "version": "23",
                            "processingState": "VALID",
                            "buildAudienceType": "INTERNAL_ONLY",
                        },
                        "relationships": {
                            "preReleaseVersion": {"data": {"id": "train-missing"}},
                        },
                    }
                ],
                "included": [],
            }
        ]
    )
    with pytest.raises(IdentityAllocationError, match="build-response-invalid"):
        list_app_builds(client, "6797299170")


def test_list_app_builds_alone_is_a_recognised_action(
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    """The flag must dispatch on its own rather than fall through to the guard."""
    monkeypatch.setattr("allocate_identity.make_token_provider", lambda: None)
    monkeypatch.setattr(
        "allocate_identity.ASCClient",
        lambda provider: FixtureClient([{"data": [], "included": []}]),
    )
    assert main(["--list-app-builds", "6797299170"]) == 0
    assert json.loads(capsys.readouterr().out) == []


def test_list_beta_groups_alone_is_a_recognised_action(
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    """The flag must dispatch on its own rather than fall through to the guard."""
    monkeypatch.setattr("allocate_identity.make_token_provider", lambda: None)
    monkeypatch.setattr(
        "allocate_identity.ASCClient",
        lambda provider: FixtureClient([{"data": []}]),
    )
    assert main(["--list-beta-groups", "6804252324"]) == 0
    assert json.loads(capsys.readouterr().out) == []
