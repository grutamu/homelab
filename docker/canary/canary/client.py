"""A small HTTP client whose errors are safe to publish.

Failure text ends up in Prometheus, Discord and public CI logs, so it never
contains a URL, a header or a response body.
"""

import json
import socket
import urllib.error
import urllib.parse
import urllib.request


class CheckFailed(Exception):
    """The app answered wrongly or not at all. The text is shown to people."""


class Response:
    def __init__(self, status, body, headers):
        self.status = status
        self.body = body
        self.headers = headers

    def json(self):
        try:
            return json.loads(self.body)
        except ValueError:
            raise CheckFailed("answered with something that is not JSON") from None


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    # A redirect usually means "log in first", which must never look like success.
    def redirect_request(self, *args, **kwargs):
        return None


_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirect)


def _explain(exc):
    reason = getattr(exc, "reason", exc)
    if isinstance(reason, socket.gaierror):
        return "name does not resolve (container gone?)"
    if isinstance(reason, TimeoutError):
        return "timed out"
    if isinstance(reason, ConnectionRefusedError):
        return "connection refused"
    if isinstance(reason, OSError) and reason.strerror:
        return reason.strerror.lower()
    return type(reason).__name__


def fetch(url, *, method="GET", headers=None, json_body=None, form=None,
          timeout=10, ok=(200,)):
    headers = dict(headers or {})
    data = None
    if json_body is not None:
        data = json.dumps(json_body).encode()
        headers["Content-Type"] = "application/json"
    elif form is not None:
        data = urllib.parse.urlencode(form).encode()
    request = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with _OPENER.open(request, timeout=timeout) as resp:
            result = Response(resp.status, resp.read(), resp.headers)
    except urllib.error.HTTPError as exc:
        with exc:
            result = Response(exc.code, exc.read(), exc.headers)
    except Exception as exc:  # noqa: BLE001 - every transport error is a failure
        raise CheckFailed(_explain(exc)) from None
    if result.status not in ok:
        raise CheckFailed(f"answered HTTP {result.status}")
    return result


def expect(condition, message):
    if not condition:
        raise CheckFailed(message)
