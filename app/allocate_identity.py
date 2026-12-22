#!/usr/bin/env -S /Users/dave/.local/bin/uv run --with pyjwt --with cryptography python
"""Allocate one Gradus iOS App Store Connect identity through the fixed broker.

Only the fixed product is accepted.  The script reads the checked-out
Gradus marketing version, performs GET-only ASC requests through the existing
redacting client, and writes one typed proof.  Raw responses and credentials
never leave memory.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import re
import sys
from collections.abc import Mapping
from datetime import datetime, timezone
from pathlib import Path
from typing import Any
from urllib.parse import quote

from _asc_api import API_BASE, ASCClient, ASCError, make_token_provider
from release_candidate.retired_identity import retired_candidate_successor_build

PRODUCT = "gradus-ios"
BUNDLE_ID = "com.zerodelta.gradus.ios"
WIDGET_BUNDLE_ID = "com.zerodelta.gradus.ios.widget"
WIDGET_PROFILE_NAME = "Gradus Widget App Store (API-created)"
WIDGET_PROFILE_FILENAME = "gradus-widget-app-store.provisionprofile"
IOS_APP_GROUP_PROFILE_NAME = "Gradus iOS App Store App Group (API-created)"
IOS_APP_PROFILE_FILENAME = "gradus-ios-app-store.provisionprofile"
DISTRIBUTION_CERTIFICATE_SHA1 = "FD247ACDEBCD05C725AE29B40218FB0F57807A2C"
EVIDENCE_PATH = Path(".release-state/evidence/allocate-identity.json")
_SEMVER = re.compile(r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")
_POSITIVE_INTEGER = re.compile(r"^[1-9][0-9]*$")


class IdentityAllocationError(ValueError):
    """Raised when the fixed ASC response cannot produce a safe proof."""


def _asc_error_label(error: ASCError) -> str:
    """Return a response-body-free ASC diagnostic label for attended release failures."""

    code = error.outcome.diagnostic_code
    return error.outcome.error_class if code is None else f"{error.outcome.error_class}-{code}"


def _version_shape(value: Any) -> str:
    """Return a value-free diagnostic category for an invalid version."""

    if not isinstance(value, str):
        return "type"
    if not value:
        return "empty"
    parts = value.split(".")
    if len(parts) != 3:
        return f"components-{len(parts)}"
    if any(not part.isdigit() for part in parts):
        return "nonnumeric"
    if any(len(part) > 1 and part.startswith("0") for part in parts):
        return "leading-zero"
    return "unknown"


def _semver(value: Any, *, label: str) -> tuple[int, int, int]:
    if not isinstance(value, str) or not _SEMVER.fullmatch(value):
        raise IdentityAllocationError(f"{label}-invalid-{_version_shape(value)}")
    return tuple(int(part) for part in value.split("."))  # type: ignore[return-value]


def _remote_semver(value: Any) -> tuple[int, int, int]:
    """Normalize an abbreviated historic ASC version without weakening candidates."""

    if not isinstance(value, str):
        raise IdentityAllocationError(f"remote-marketing-version-invalid-{_version_shape(value)}")
    parts = value.split(".")
    if len(parts) not in (1, 2, 3) or any(not part.isdigit() for part in parts):
        raise IdentityAllocationError(f"remote-marketing-version-invalid-{_version_shape(value)}")
    if any(len(part) > 1 and part.startswith("0") for part in parts):
        raise IdentityAllocationError(f"remote-marketing-version-invalid-{_version_shape(value)}")
    return tuple(int(part) for part in (*parts, "0", "0")[:3])  # type: ignore[return-value]


def _positive_integer(value: Any, *, label: str) -> int:
    if isinstance(value, bool) or not _POSITIVE_INTEGER.fullmatch(str(value)):
        raise IdentityAllocationError(f"{label}-invalid")
    return int(value)


def read_marketing_version(project_path: Path) -> str:
    """Read the fixed GradusiOS marketing version from project.yml."""

    try:
        text = project_path.read_text(encoding="utf-8")
    except (OSError, UnicodeError) as exc:
        raise IdentityAllocationError("project-version-unreadable") from exc
    target = re.search(r"(?m)^  GradusiOS:\s*$", text)
    if target is None:
        raise IdentityAllocationError("project-target-missing")
    next_target = re.search(r"(?m)^  [A-Za-z0-9_]+:\s*$", text[target.end() :])
    section = text[target.end() :]
    if next_target is not None:
        section = section[: next_target.start()]
    match = re.search(r'(?m)^\s+MARKETING_VERSION:\s*["\']?([^"\'\s]+)', section)
    if match is None:
        raise IdentityAllocationError("project-version-missing")
    version = match.group(1)
    _semver(version, label="marketing-version")
    return version


def _one_app(client: ASCClient, bundle_id: str = BUNDLE_ID) -> str:
    payload = client.request("GET", f"/apps?filter[bundleId]={quote(bundle_id, safe='')}")
    if not isinstance(payload, Mapping) or not isinstance(payload.get("data"), list):
        raise IdentityAllocationError("app-response-invalid")
    entries = payload["data"]
    if len(entries) != 1 or not isinstance(entries[0], Mapping):
        raise IdentityAllocationError("app-identity-ambiguous")
    app_id = entries[0].get("id")
    attributes = entries[0].get("attributes")
    if (
        not isinstance(app_id, str)
        or not app_id
        or not isinstance(attributes, Mapping)
        or attributes.get("bundleId") != bundle_id
    ):
        raise IdentityAllocationError("app-identity-invalid")
    return app_id


def ensure_distribution_profile(
    client: ASCClient,
    profiles_dir: Path,
    *,
    bundle_identifier: str,
    profile_name: str,
    profile_filename: str,
) -> dict[str, str | bool]:
    """Create or refresh one exact Gradus App Store provisioning profile."""

    bundle_payload = client.request(
        "GET", f"/bundleIds?filter[identifier]={quote(bundle_identifier, safe='')}&limit=200"
    )
    bundle_data = bundle_payload.get("data") if isinstance(bundle_payload, Mapping) else None
    if not isinstance(bundle_data, list):
        raise IdentityAllocationError("profile-bundle-list-invalid")
    if not bundle_data:
        raise IdentityAllocationError("profile-bundle-list-empty")
    candidate_ids: list[str] = []
    for candidate in bundle_data:
        if (
            not isinstance(candidate, Mapping)
            or candidate.get("type") != "bundleIds"
            or not isinstance(candidate.get("id"), str)
            or not candidate["id"]
        ):
            raise IdentityAllocationError("profile-bundle-list-invalid")
        candidate_ids.append(candidate["id"])
    if len(set(candidate_ids)) != len(candidate_ids):
        raise IdentityAllocationError("profile-bundle-list-ambiguous")
    matching_bundle_ids: list[str] = []
    for candidate_id in candidate_ids:
        bundle = client.request("GET", f"/bundleIds/{candidate_id}")
        detail = bundle.get("data") if isinstance(bundle, Mapping) else None
        if (
            not isinstance(detail, Mapping)
            or detail.get("type") != "bundleIds"
            or detail.get("id") != candidate_id
            or not isinstance(detail.get("attributes"), Mapping)
            or not isinstance(detail["attributes"].get("identifier"), str)
        ):
            raise IdentityAllocationError("profile-bundle-detail-invalid")
        if detail["attributes"]["identifier"] == bundle_identifier:
            matching_bundle_ids.append(candidate_id)
    if not matching_bundle_ids:
        raise IdentityAllocationError("profile-bundle-identity-missing")
    if len(matching_bundle_ids) != 1:
        raise IdentityAllocationError("profile-bundle-identity-ambiguous")
    bundle_id = matching_bundle_ids[0]

    certificates = client.request(
        "GET", "/certificates?filter[certificateType]=DISTRIBUTION&limit=50"
    )
    certificate_data = certificates.get("data") if isinstance(certificates, Mapping) else None
    if not isinstance(certificate_data, list):
        raise IdentityAllocationError("widget-profile-certificate-ambiguous")
    certificate_ids = [
        certificate["id"]
        for certificate in certificate_data
        if isinstance(certificate, Mapping)
        and certificate.get("type") == "certificates"
        and isinstance(certificate.get("id"), str)
        and certificate.get("id")
    ]
    if len(certificate_ids) != len(certificate_data) or not certificate_ids:
        raise IdentityAllocationError("widget-profile-certificate-ambiguous")
    matching_certificate_ids: list[str] = []
    for candidate_id in certificate_ids:
        certificate = client.request("GET", f"/certificates/{candidate_id}")
        content = (
            certificate.get("data", {}).get("attributes", {}).get("certificateContent")
            if isinstance(certificate, Mapping)
            else None
        )
        if not isinstance(content, str):
            raise IdentityAllocationError("widget-profile-certificate-content-invalid")
        try:
            certificate_der = base64.b64decode(content, validate=True)
        except (ValueError, UnicodeError) as exc:
            raise IdentityAllocationError("widget-profile-certificate-content-invalid") from exc
        if hashlib.sha1(certificate_der).hexdigest().upper() == DISTRIBUTION_CERTIFICATE_SHA1:
            matching_certificate_ids.append(candidate_id)
    if len(matching_certificate_ids) != 1:
        raise IdentityAllocationError("widget-profile-signing-certificate-unavailable")
    certificate_id = matching_certificate_ids[0]

    listed = client.request("GET", f"/bundleIds/{bundle_id}/profiles")
    profile_data = listed.get("data") if isinstance(listed, Mapping) else None
    if not isinstance(profile_data, list):
        raise IdentityAllocationError("widget-profile-list-invalid")
    matches = [
        profile
        for profile in profile_data
        if isinstance(profile, Mapping)
        and profile.get("type") == "profiles"
        and isinstance(profile.get("id"), str)
        and isinstance(profile.get("attributes"), Mapping)
        and profile["attributes"].get("name") == profile_name
        and profile["attributes"].get("profileType") == "IOS_APP_STORE"
    ]
    if len(matches) > 1:
        raise IdentityAllocationError("widget-profile-ambiguous")
    created = not matches
    if matches:
        profile = client.request("GET", f"/profiles/{matches[0]['id']}")
    else:
        profile = client.request(
            "POST",
            "/profiles",
            {
                "data": {
                    "type": "profiles",
                    "attributes": {
                        "name": profile_name,
                        "profileType": "IOS_APP_STORE",
                    },
                    "relationships": {
                        "bundleId": {"data": {"type": "bundleIds", "id": bundle_id}},
                        "certificates": {"data": [{"type": "certificates", "id": certificate_id}]},
                    },
                }
            },
            idempotent=False,
        )
    content = (
        profile.get("data", {}).get("attributes", {}).get("profileContent")
        if isinstance(profile, Mapping)
        else None
    )
    if not isinstance(content, str):
        raise IdentityAllocationError("widget-profile-content-invalid")
    try:
        raw_profile = base64.b64decode(content, validate=True)
    except (ValueError, UnicodeError) as exc:
        raise IdentityAllocationError("widget-profile-content-invalid") from exc
    if not raw_profile:
        raise IdentityAllocationError("widget-profile-content-invalid")
    profiles_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    destination = profiles_dir / profile_filename
    temporary = destination.with_name(f".{destination.name}.tmp")
    try:
        temporary.write_bytes(raw_profile)
        temporary.chmod(0o600)
        os.replace(temporary, destination)
    finally:
        temporary.unlink(missing_ok=True)
    return {
        "bundleId": bundle_identifier,
        "created": created,
        "profileFilename": profile_filename,
    }


def ensure_widget_distribution_profile(
    client: ASCClient, profiles_dir: Path
) -> dict[str, str | bool]:
    """Create or refresh the dedicated GradusWidget App Store profile."""

    return ensure_distribution_profile(
        client,
        profiles_dir,
        bundle_identifier=WIDGET_BUNDLE_ID,
        profile_name=WIDGET_PROFILE_NAME,
        profile_filename=WIDGET_PROFILE_FILENAME,
    )


def ensure_ios_app_group_distribution_profile(
    client: ASCClient, profiles_dir: Path
) -> dict[str, str | bool]:
    """Refresh the main iOS profile after its App Group capability changed."""

    return ensure_distribution_profile(
        client,
        profiles_dir,
        bundle_identifier=BUNDLE_ID,
        profile_name=IOS_APP_GROUP_PROFILE_NAME,
        profile_filename=IOS_APP_PROFILE_FILENAME,
    )


def _pre_release_version_id(item: Any) -> str | None:
    """Read one build's preReleaseVersion linkage id, or None when absent."""

    relationships = item.get("relationships") if isinstance(item, Mapping) else None
    relation = (
        relationships.get("preReleaseVersion") if isinstance(relationships, Mapping) else None
    )
    data = relation.get("data") if isinstance(relation, Mapping) else None
    if data is None:
        return None
    identifier = data.get("id") if isinstance(data, Mapping) else None
    if not isinstance(identifier, str) or not identifier:
        raise IdentityAllocationError("build-response-invalid")
    return identifier


def _marketing_versions(included: Any) -> dict[str, dict[str, str]]:
    """Index the sideloaded preReleaseVersions by id so builds can name their train."""

    if included is None:
        return {}
    if not isinstance(included, list):
        raise IdentityAllocationError("build-response-invalid")
    versions: dict[str, dict[str, str]] = {}
    for entry in included:
        if not isinstance(entry, Mapping) or entry.get("type") != "preReleaseVersions":
            continue
        identifier = entry.get("id")
        attributes = entry.get("attributes")
        version = attributes.get("version") if isinstance(attributes, Mapping) else None
        if not isinstance(identifier, str) or not identifier:
            raise IdentityAllocationError("build-response-invalid")
        if not isinstance(version, str) or not version:
            raise IdentityAllocationError("build-response-invalid")
        train = {"marketingVersion": version}
        platform = attributes.get("platform") if isinstance(attributes, Mapping) else None
        if platform is not None:
            if not isinstance(platform, str) or not platform:
                raise IdentityAllocationError("build-response-invalid")
            train["platform"] = platform
        versions[identifier] = train
    return versions


def find_ios_testflight_build(client: ASCClient, build_number: str) -> list[dict[str, str]]:
    """Resolve a Cloud build number through the fixed Gradus iOS app relation."""

    if not isinstance(build_number, str) or not _POSITIVE_INTEGER.fullmatch(build_number):
        raise IdentityAllocationError("build-number-invalid")
    app_id = _one_app(client)
    payload = client.request(
        "GET",
        f"/builds?filter[app]={quote(app_id, safe='')}&filter[version]={quote(build_number, safe='')}&"
        "fields[builds]=version,processingState,buildAudienceType,preReleaseVersion&"
        "include=preReleaseVersion&fields[preReleaseVersions]=version,platform&limit=50",
    )
    if not isinstance(payload, Mapping) or not isinstance(payload.get("data"), list):
        raise IdentityAllocationError("build-response-invalid")
    marketing = _marketing_versions(payload.get("included"))
    results: list[dict[str, str]] = []
    for item in payload["data"]:
        attributes = item.get("attributes") if isinstance(item, Mapping) else None
        build_id = item.get("id") if isinstance(item, Mapping) else None
        version = attributes.get("version") if isinstance(attributes, Mapping) else None
        state = attributes.get("processingState") if isinstance(attributes, Mapping) else None
        audience = attributes.get("buildAudienceType") if isinstance(attributes, Mapping) else None
        if not all(
            isinstance(value, str) and value for value in (build_id, version, state, audience)
        ):
            raise IdentityAllocationError("build-response-invalid")
        record = {
            "buildId": build_id,
            "buildNumber": version,
            "processingState": state,
            "distributionAudience": audience,
        }
        pre_release = _pre_release_version_id(item)
        if pre_release is not None:
            if pre_release not in marketing:
                raise IdentityAllocationError("build-response-invalid")
            record.update(marketing[pre_release])
        results.append(record)
    return results


def read_testflight_build(client: ASCClient, build_id: str) -> dict[str, str]:
    """Read one TestFlight build by id, whichever app it belongs to."""

    if not isinstance(build_id, str) or not build_id:
        raise IdentityAllocationError("build-id-invalid")
    payload = client.request(
        "GET",
        f"/builds/{quote(build_id, safe='')}?"
        "fields[builds]=version,processingState,buildAudienceType,uploadedDate,expired,"
        "preReleaseVersion&include=preReleaseVersion&fields[preReleaseVersions]=version,platform",
    )
    data = payload.get("data") if isinstance(payload, Mapping) else None
    attributes = data.get("attributes") if isinstance(data, Mapping) else None
    if not isinstance(data, Mapping) or not isinstance(attributes, Mapping):
        raise IdentityAllocationError("build-response-invalid")
    record: dict[str, str] = {}
    for source, key in (
        ("version", "buildNumber"),
        ("processingState", "processingState"),
        ("buildAudienceType", "distributionAudience"),
        ("uploadedDate", "uploadedDate"),
    ):
        value = attributes.get(source)
        if not isinstance(value, str) or not value:
            raise IdentityAllocationError("build-response-invalid")
        record[key] = value
    record["buildId"] = build_id
    expired = attributes.get("expired")
    if expired is not None:
        if not isinstance(expired, bool):
            raise IdentityAllocationError("build-response-invalid")
        record["expired"] = "true" if expired else "false"
    marketing = _marketing_versions(payload.get("included"))
    pre_release = _pre_release_version_id(data)
    if pre_release is not None:
        if pre_release not in marketing:
            raise IdentityAllocationError("build-response-invalid")
        record.update(marketing[pre_release])
    return record


def list_app_records(client: ASCClient) -> list[dict[str, str]]:
    """List every App Store Connect app record the key can see, with its bundle id."""

    payload = client.request("GET", "/apps?fields[apps]=bundleId,name,sku&limit=200")
    if not isinstance(payload, Mapping) or not isinstance(payload.get("data"), list):
        raise IdentityAllocationError("apps-response-invalid")
    records: list[dict[str, str]] = []
    seen_ids: set[str] = set()
    for app in payload["data"]:
        if not isinstance(app, Mapping):
            raise IdentityAllocationError("apps-response-invalid")
        app_id = app.get("id")
        attributes = app.get("attributes")
        if (
            app.get("type") != "apps"
            or not isinstance(app_id, str)
            or not app_id
            or app_id in seen_ids
            or not isinstance(attributes, Mapping)
        ):
            raise IdentityAllocationError("apps-response-ambiguous")
        record = {"id": app_id}
        for key in ("bundleId", "name", "sku"):
            value = attributes.get(key)
            if not isinstance(value, str) or not value:
                raise IdentityAllocationError("apps-response-invalid")
            record[key] = value
        seen_ids.add(app_id)
        records.append(record)
    return records


def list_beta_groups(client: ASCClient, app_id: str) -> list[dict[str, str]]:
    """List one app record's beta groups so a missing tester route is visible."""

    if not isinstance(app_id, str) or not app_id:
        raise IdentityAllocationError("app-id-invalid")
    payload = client.request(
        "GET",
        f"/apps/{quote(app_id, safe='')}/betaGroups?"
        "fields[betaGroups]=name,isInternalGroup,hasAccessToAllBuilds&limit=200",
    )
    if not isinstance(payload, Mapping) or not isinstance(payload.get("data"), list):
        raise IdentityAllocationError("beta-groups-response-invalid")
    groups: list[dict[str, str]] = []
    seen_ids: set[str] = set()
    for group in payload["data"]:
        if not isinstance(group, Mapping):
            raise IdentityAllocationError("beta-groups-response-invalid")
        group_id = group.get("id")
        attributes = group.get("attributes")
        if (
            group.get("type") != "betaGroups"
            or not isinstance(group_id, str)
            or not group_id
            or group_id in seen_ids
            or not isinstance(attributes, Mapping)
        ):
            raise IdentityAllocationError("beta-groups-response-ambiguous")
        name = attributes.get("name")
        if not isinstance(name, str) or not name:
            raise IdentityAllocationError("beta-groups-response-invalid")
        record = {"id": group_id, "name": name}
        for key in ("isInternalGroup", "hasAccessToAllBuilds"):
            value = attributes.get(key)
            if not isinstance(value, bool):
                raise IdentityAllocationError("beta-groups-response-invalid")
            record[key] = "true" if value else "false"
        seen_ids.add(group_id)
        groups.append(record)
    return groups


def list_app_builds(client: ASCClient, app_id: str) -> list[dict[str, str]]:
    """List one app record's recent builds so a number collision is visible up front."""

    if not isinstance(app_id, str) or not app_id:
        raise IdentityAllocationError("app-id-invalid")
    payload = client.request(
        "GET",
        f"/builds?filter[app]={quote(app_id, safe='')}&"
        "fields[builds]=version,processingState,buildAudienceType,uploadedDate,expired,"
        "preReleaseVersion&include=preReleaseVersion&fields[preReleaseVersions]=version,platform&"
        "sort=-uploadedDate&limit=50",
    )
    if not isinstance(payload, Mapping) or not isinstance(payload.get("data"), list):
        raise IdentityAllocationError("build-response-invalid")
    marketing = _marketing_versions(payload.get("included"))
    builds: list[dict[str, str]] = []
    for item in payload["data"]:
        if not isinstance(item, Mapping):
            raise IdentityAllocationError("build-response-invalid")
        attributes = item.get("attributes")
        build_id = item.get("id")
        if (
            item.get("type") != "builds"
            or not isinstance(build_id, str)
            or not build_id
            or not isinstance(attributes, Mapping)
        ):
            raise IdentityAllocationError("build-response-invalid")
        record = {"buildId": build_id}
        for source, key in (
            ("version", "buildNumber"),
            ("processingState", "processingState"),
            ("buildAudienceType", "distributionAudience"),
        ):
            value = attributes.get(source)
            if not isinstance(value, str) or not value:
                raise IdentityAllocationError("build-response-invalid")
            record[key] = value
        uploaded = attributes.get("uploadedDate")
        if uploaded is not None:
            if not isinstance(uploaded, str) or not uploaded:
                raise IdentityAllocationError("build-response-invalid")
            record["uploadedDate"] = uploaded
        pre_release = _pre_release_version_id(item)
        if pre_release is not None:
            if pre_release not in marketing:
                raise IdentityAllocationError("build-response-invalid")
            record.update(marketing[pre_release])
        builds.append(record)
    return builds


def inspect_testflight_build_app(client: ASCClient, build_id: str) -> dict[str, bool | str]:
    """Check whether one TestFlight build belongs to the fixed Gradus iOS app."""

    if not isinstance(build_id, str) or not build_id:
        raise IdentityAllocationError("build-id-invalid")
    expected_app_id = _one_app(client)
    payload = client.request("GET", f"/builds/{quote(build_id, safe='')}/app?fields[apps]=bundleId")
    data = payload.get("data") if isinstance(payload, Mapping) else None
    app_id = data.get("id") if isinstance(data, Mapping) else None
    attributes = data.get("attributes") if isinstance(data, Mapping) else None
    bundle_id = attributes.get("bundleId") if isinstance(attributes, Mapping) else None
    if not isinstance(app_id, str) or not app_id or not isinstance(bundle_id, str) or not bundle_id:
        raise IdentityAllocationError("build-app-relationship-invalid")
    return {
        "buildAppPresent": True,
        "belongsToGradusiOS": app_id == expected_app_id,
        "bundleId": bundle_id,
    }


def internal_group_assignment_state(client: ASCClient, *, build_id: str, group_id: str) -> str:
    """Return whether one build is available through the confirmed internal group."""

    if (
        not isinstance(build_id, str)
        or not build_id
        or not isinstance(group_id, str)
        or not group_id
    ):
        raise IdentityAllocationError("testflight-assignment-id-invalid")
    try:
        app_id = _one_app(client)
    except ASCError as exc:
        raise IdentityAllocationError(
            f"testflight-assignment-app-lookup-{_asc_error_label(exc)}"
        ) from exc
    try:
        group_payload = client.request(
            "GET",
            f"/apps/{quote(app_id, safe='')}/betaGroups?"
            "fields[betaGroups]=isInternalGroup,hasAccessToAllBuilds&limit=200",
        )
    except ASCError as exc:
        raise IdentityAllocationError(
            f"testflight-assignment-group-lookup-{_asc_error_label(exc)}"
        ) from exc
    if not isinstance(group_payload, Mapping) or not isinstance(group_payload.get("data"), list):
        raise IdentityAllocationError("testflight-group-response-invalid")
    groups = [
        item
        for item in group_payload["data"]
        if isinstance(item, Mapping) and item.get("id") == group_id
    ]
    if len(groups) != 1:
        raise IdentityAllocationError("testflight-group-not-in-app")
    group = groups[0]
    attributes = group.get("attributes")
    if (
        group.get("type") != "betaGroups"
        or group.get("id") != group_id
        or not isinstance(attributes, Mapping)
        or attributes.get("isInternalGroup") is not True
        or not isinstance(attributes.get("hasAccessToAllBuilds"), bool)
    ):
        raise IdentityAllocationError("testflight-group-response-invalid")
    if attributes["hasAccessToAllBuilds"]:
        return "allBuildsAccess"
    try:
        payload = client.request(
            "GET",
            f"/betaGroups/{quote(group_id, safe='')}/builds?limit=200",
        )
    except ASCError as exc:
        raise IdentityAllocationError(
            f"testflight-assignment-group-build-lookup-{_asc_error_label(exc)}"
        ) from exc
    if not isinstance(payload, Mapping) or not isinstance(payload.get("data"), list):
        raise IdentityAllocationError("testflight-assignment-response-invalid")
    build_ids: set[str] = set()
    for build in payload["data"]:
        candidate_id = build.get("id") if isinstance(build, Mapping) else None
        if not isinstance(candidate_id, str) or not candidate_id or candidate_id in build_ids:
            raise IdentityAllocationError("testflight-assignment-response-invalid")
        build_ids.add(candidate_id)
    if build_id in build_ids:
        return "alreadyAssigned"
    return "unassigned"


def inspect_internal_group_assignment(
    client: ASCClient, *, build_id: str, group_id: str
) -> dict[str, str]:
    """Read one exact TestFlight build/group relation without mutating Apple state."""

    return {
        "buildId": build_id,
        "assignment": internal_group_assignment_state(client, build_id=build_id, group_id=group_id),
    }


def assign_build_to_internal_group(
    client: ASCClient, *, build_id: str, group_id: str
) -> dict[str, str]:
    """Add one internal-only build to the previously confirmed internal group."""

    state = internal_group_assignment_state(client, build_id=build_id, group_id=group_id)
    if state != "unassigned":
        return {"buildId": build_id, "assignment": state}
    try:
        client.request(
            "POST",
            f"/betaGroups/{quote(group_id, safe='')}/relationships/builds",
            {"data": [{"type": "builds", "id": build_id}]},
            idempotent=False,
        )
    except ASCError as exc:
        raise IdentityAllocationError(
            f"testflight-assignment-write-{_asc_error_label(exc)}"
        ) from exc
    return {"buildId": build_id, "assignment": "assigned"}


def _next_path(value: Any) -> str | None:
    if value is None:
        return None
    if not isinstance(value, str) or not value:
        raise IdentityAllocationError("build-pagination-invalid")
    if value.startswith("/v1/"):
        return value
    if value.startswith(f"{API_BASE}/"):
        return value
    raise IdentityAllocationError("build-pagination-invalid")


def _builds(
    client: ASCClient, app_id: str
) -> tuple[list[Mapping[str, Any]], list[Mapping[str, Any]]]:
    """Read all iOS builds and their included pre-release versions."""

    path = f"/builds?filter[app]={quote(app_id, safe='')}&filter[preReleaseVersion.platform]=IOS&include=preReleaseVersion&limit=200"
    builds: list[Mapping[str, Any]] = []
    prereleases: list[Mapping[str, Any]] = []
    while path is not None:
        payload = client.request("GET", path)
        if not isinstance(payload, Mapping) or not isinstance(payload.get("data"), list):
            raise IdentityAllocationError("build-response-invalid")
        for item in payload["data"]:
            if not isinstance(item, Mapping):
                raise IdentityAllocationError("build-response-invalid")
            builds.append(item)
        included = payload.get("included", [])
        if not isinstance(included, list):
            raise IdentityAllocationError("build-response-invalid")
        for item in included:
            if not isinstance(item, Mapping):
                raise IdentityAllocationError("build-response-invalid")
            prereleases.append(item)
        links = payload.get("links")
        path = _next_path(links.get("next") if isinstance(links, Mapping) else None)
    return builds, prereleases


def _identity_observation(client: ASCClient, app_id: str) -> tuple[str | None, int, bytes]:
    builds, prereleases = _builds(client, app_id)
    versions: dict[str, str] = {}
    for item in prereleases:
        if item.get("type") != "preReleaseVersions":
            continue
        identifier = item.get("id")
        attributes = item.get("attributes")
        if not isinstance(identifier, str) or not identifier or not isinstance(attributes, Mapping):
            raise IdentityAllocationError("prerelease-response-invalid")
        version = attributes.get("version")
        platform = attributes.get("platform")
        _remote_semver(version)
        if platform != "IOS":
            raise IdentityAllocationError("prerelease-platform-invalid")
        versions[identifier] = str(version)

    highest_version: str | None = None
    highest_key: tuple[int, int, int] | None = None
    highest_build = 0
    normalized: list[dict[str, Any]] = []
    for item in builds:
        identifier = item.get("id")
        attributes = item.get("attributes")
        relationships = item.get("relationships")
        if (
            not isinstance(identifier, str)
            or not identifier
            or not isinstance(attributes, Mapping)
            or not isinstance(relationships, Mapping)
        ):
            raise IdentityAllocationError("build-response-invalid")
        build = _positive_integer(attributes.get("version"), label="remote-build")
        relation = relationships.get("preReleaseVersion")
        relation_data = relation.get("data") if isinstance(relation, Mapping) else None
        prerelease_id = relation_data.get("id") if isinstance(relation_data, Mapping) else None
        if not isinstance(prerelease_id, str) or prerelease_id not in versions:
            raise IdentityAllocationError("build-prerelease-binding-invalid")
        marketing_version = versions[prerelease_id]
        version_key = _remote_semver(marketing_version)
        if highest_key is None or version_key > highest_key:
            highest_key = version_key
            highest_version = marketing_version
        highest_build = max(highest_build, build)
        normalized.append({"id": identifier, "build": build, "marketingVersion": marketing_version})
    response_material = json.dumps(
        {"appId": app_id, "builds": normalized}, sort_keys=True, separators=(",", ":")
    ).encode("utf-8")
    return highest_version, highest_build, response_material


def make_proof(
    client: ASCClient,
    *,
    product: str,
    marketing_version: str,
    observed_at: str | None = None,
) -> dict[str, Any]:
    """Build one exact central identity-allocation operation proof."""

    if product != PRODUCT:
        raise IdentityAllocationError("product-unsupported")
    _semver(marketing_version, label="marketing-version")
    app_id = _one_app(client)
    remote_version, remote_build, response_material = _identity_observation(client, app_id)
    proof = {
        "proofVersion": "1.0.0",
        "operationClass": "identityAllocation",
        "result": "passed",
        "marketingVersion": marketing_version,
        "buildNumber": remote_build + 1,
        "responseSha256": hashlib.sha256(response_material).hexdigest(),
        "productKey": product,
        "remoteHighestMarketingVersion": remote_version,
        "remoteHighestBuildNumber": remote_build,
        "observedAt": observed_at
        or datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
    }
    return proof


def write_proof(path: Path, proof: Mapping[str, Any]) -> None:
    """Create the fixed evidence file exclusively without overwriting it."""

    encoded = json.dumps(dict(proof), sort_keys=True, separators=(",", ":")).encode("utf-8") + b"\n"
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    descriptor = -1
    try:
        descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o400)
    except FileExistsError as exc:
        raise IdentityAllocationError("identity-proof-already-exists") from exc
    try:
        with os.fdopen(descriptor, "wb") as handle:
            descriptor = -1
            handle.write(encoded)
            handle.flush()
            os.fsync(handle.fileno())
    finally:
        if descriptor >= 0:
            os.close(descriptor)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="allocate_identity")
    parser.add_argument("--product", choices=(PRODUCT,), required=False)
    parser.add_argument(
        "--list-app-records",
        action="store_true",
        help="Print every App Store Connect app record the key can see, with its bundle ID",
    )
    parser.add_argument(
        "--list-beta-groups",
        metavar="APP_ID",
        help="Print beta groups for one app record returned by --list-app-records",
    )
    parser.add_argument(
        "--list-app-builds",
        metavar="APP_ID",
        help="Print recent builds for one app record returned by --list-app-records",
    )
    parser.add_argument(
        "--find-ios-testflight-build",
        metavar="BUILD_NUMBER",
        help="Resolve an iOS TestFlight build number through the fixed Gradus app",
    )
    parser.add_argument(
        "--read-testflight-build",
        metavar="BUILD_ID",
        help="Print safe state for one TestFlight build, whichever app owns it",
    )
    parser.add_argument(
        "--inspect-testflight-build-app",
        metavar="BUILD_ID",
        help="Print whether one TestFlight build belongs to the fixed Gradus iOS app",
    )
    parser.add_argument("--assign-internal-testflight-build", action="store_true")
    parser.add_argument("--inspect-internal-testflight-build", action="store_true")
    parser.add_argument("--ensure-widget-profile", action="store_true")
    parser.add_argument("--ensure-ios-app-group-profile", action="store_true")
    parser.add_argument("--build-id", help="Processed TestFlight build ID")
    parser.add_argument("--group-id", help="Confirmed internal tester group ID")
    args = parser.parse_args(argv)

    if args.product and (
        args.list_app_records
        or args.list_beta_groups
        or args.list_app_builds
        or args.find_ios_testflight_build
        or args.read_testflight_build
        or args.inspect_testflight_build_app
        or args.assign_internal_testflight_build
        or args.inspect_internal_testflight_build
        or args.ensure_widget_profile
        or args.ensure_ios_app_group_profile
    ):
        print(
            "FAIL: cannot combine --product with other options",
            file=sys.stderr,
        )
        return 1

    if args.product is not None:
        try:
            project_root = Path.cwd()
            proof = make_proof(
                ASCClient(make_token_provider()),
                product=args.product,
                marketing_version=read_marketing_version(project_root / "app" / "project.yml"),
            )
            retired_successor = retired_candidate_successor_build(proof, project_root)
            if retired_successor is not None:
                proof["buildNumber"] = retired_successor
            write_proof(project_root / EVIDENCE_PATH, proof)
        except ASCError as exc:
            # Emit only the typed transport classification.  The broker boundary
            # needs an actionable failure code, never an ASC response body or
            # credential-bearing diagnostic.
            print(f"FAIL: identity allocation failed ({exc.outcome.error_class})", file=sys.stderr)
            return 1
        except IdentityAllocationError as exc:
            print(f"FAIL: identity allocation failed ({exc})", file=sys.stderr)
            return 1
        except (OSError, ValueError):
            print("FAIL: identity allocation failed", file=sys.stderr)
            return 1
        return 0

    if args.ensure_widget_profile:
        try:
            receipt = ensure_widget_distribution_profile(
                ASCClient(make_token_provider()),
                Path.home() / "Library" / "MobileDevice" / "Provisioning Profiles",
            )
            print(json.dumps(receipt, sort_keys=True, separators=(",", ":")))
            return 0
        except ASCError as exc:
            print(f"FAIL: widget profile failed ({_asc_error_label(exc)})", file=sys.stderr)
            return 1

    if args.ensure_ios_app_group_profile:
        try:
            receipt = ensure_ios_app_group_distribution_profile(
                ASCClient(make_token_provider()),
                Path.home() / "Library" / "MobileDevice" / "Provisioning Profiles",
            )
            print(json.dumps(receipt, sort_keys=True, separators=(",", ":")))
            return 0
        except ASCError as exc:
            print(f"FAIL: iOS App Group profile failed ({_asc_error_label(exc)})", file=sys.stderr)
            return 1
        except IdentityAllocationError as exc:
            print(f"FAIL: iOS App Group profile failed ({exc})", file=sys.stderr)
            return 1
        except OSError:
            print("FAIL: iOS App Group profile failed", file=sys.stderr)
            return 1
        except IdentityAllocationError as exc:
            print(f"FAIL: widget profile failed ({exc})", file=sys.stderr)
            return 1
        except OSError:
            print("FAIL: widget profile failed", file=sys.stderr)
            return 1

    if args.find_ios_testflight_build:
        try:
            builds = find_ios_testflight_build(
                ASCClient(make_token_provider()), args.find_ios_testflight_build
            )
            print(json.dumps(builds, sort_keys=True, separators=(",", ":")))
            return 0
        except ASCError as exc:
            print(f"FAIL: build lookup failed ({exc.outcome.error_class})", file=sys.stderr)
            return 1

    if args.read_testflight_build:
        try:
            record = read_testflight_build(
                ASCClient(make_token_provider()), args.read_testflight_build
            )
            print(json.dumps(record, sort_keys=True, separators=(",", ":")))
            return 0
        except ASCError as exc:
            print(f"FAIL: build read failed ({exc.outcome.error_class})", file=sys.stderr)
            return 1
        except IdentityAllocationError as exc:
            print(f"FAIL: build read failed ({exc})", file=sys.stderr)
            return 1

    if args.inspect_testflight_build_app:
        try:
            binding = inspect_testflight_build_app(
                ASCClient(make_token_provider()), args.inspect_testflight_build_app
            )
            print(json.dumps(binding, sort_keys=True, separators=(",", ":")))
            return 0
        except ASCError as exc:
            print(f"FAIL: build binding failed ({exc.outcome.error_class})", file=sys.stderr)
            return 1
        except IdentityAllocationError as exc:
            print(f"FAIL: build binding failed ({exc})", file=sys.stderr)
            return 1

    if args.assign_internal_testflight_build or args.inspect_internal_testflight_build:
        if not args.build_id or not args.group_id:
            print("FAIL: TestFlight assignment requires build and group IDs", file=sys.stderr)
            return 1
        try:
            action = (
                assign_build_to_internal_group
                if args.assign_internal_testflight_build
                else inspect_internal_group_assignment
            )
            receipt = action(
                ASCClient(make_token_provider()), build_id=args.build_id, group_id=args.group_id
            )
            print(json.dumps(receipt, sort_keys=True, separators=(",", ":")))
            return 0
        except ASCError as exc:
            print(
                f"FAIL: TestFlight assignment failed ({exc.outcome.error_class})", file=sys.stderr
            )
            return 1
        except IdentityAllocationError as exc:
            print(f"FAIL: TestFlight assignment failed ({exc})", file=sys.stderr)
            return 1

    if args.list_app_builds is not None:
        try:
            builds = list_app_builds(ASCClient(make_token_provider()), args.list_app_builds)
            print(json.dumps(builds, sort_keys=True, separators=(",", ":")))
            return 0
        except ASCError as exc:
            print(f"FAIL: app build listing failed ({exc.outcome.error_class})", file=sys.stderr)
            return 1
        except IdentityAllocationError as exc:
            print(f"FAIL: app build listing failed ({exc})", file=sys.stderr)
            return 1

    if args.list_beta_groups is not None:
        try:
            groups = list_beta_groups(ASCClient(make_token_provider()), args.list_beta_groups)
            print(json.dumps(groups, sort_keys=True, separators=(",", ":")))
            return 0
        except ASCError as exc:
            print(f"FAIL: beta group listing failed ({exc.outcome.error_class})", file=sys.stderr)
            return 1
        except IdentityAllocationError as exc:
            print(f"FAIL: beta group listing failed ({exc})", file=sys.stderr)
            return 1

    if args.list_app_records:
        try:
            records = list_app_records(ASCClient(make_token_provider()))
            print(json.dumps(records, sort_keys=True, separators=(",", ":")))
            return 0
        except ASCError as exc:
            print(f"FAIL: app record listing failed ({exc.outcome.error_class})", file=sys.stderr)
            return 1
        except IdentityAllocationError as exc:
            print(f"FAIL: app record listing failed ({exc})", file=sys.stderr)
            return 1

    print(
        "FAIL: --product, --list-app-records, --list-beta-groups, --list-app-builds, --find-ios-testflight-build, --read-testflight-build, --inspect-testflight-build-app, --assign-internal-testflight-build, --inspect-internal-testflight-build, --ensure-widget-profile, or --ensure-ios-app-group-profile is required",
        file=sys.stderr,
    )
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
