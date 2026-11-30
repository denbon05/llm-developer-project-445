"""Проверка токенов на MCP-сервере: сервер не доверяет вызывающему.

Каждый MCP-сервер контура — OAuth 2.1 resource server: входящий Bearer
проверяется самим сервером — подпись по открытому ключу издателя (JWKS),
издатель (iss) и адресат (aud) должны быть своими, срок (exp) — живым.
Неверная подпись, чужой издатель, токен не для этого сервера, истёкший
срок — 401, вызов не обслуживается.

Кэш открытых ключей (JwkCache) забирает ключи из публикации издателя и
обновляет их при незнакомом kid — так смена ключа издателем не требует
перезапуска потребителей. Запрос идёт мимо системного прокси.
"""

from __future__ import annotations

import time
from typing import TYPE_CHECKING

import httpx2
import jwt
from cryptography.hazmat.primitives.asymmetric.rsa import RSAPublicKey
from jwt.algorithms import RSAAlgorithm
from mcp.server.auth.provider import AccessToken, TokenVerifier
from mcp.server.auth.routes import create_protected_resource_routes
from starlette.routing import Route

from core.config import ISSUER_URL
from core.logging import get_logger

if TYPE_CHECKING:
    from mcp.server import MCPServer

logger = get_logger(__name__)


class JwkCache:
    """Открытые ключи издателя: забрать, закэшировать, обновить при смене."""

    def __init__(self, jwks_url: str) -> None:
        self.jwks_url = jwks_url
        self._keys: dict[str, dict] = {}
        self._fetched_at = 0.0

    async def _fetch(self) -> None:
        async with httpx2.AsyncClient(trust_env=False, timeout=10) as client:
            response = await client.get(self.jwks_url)
            response.raise_for_status()
        self._keys = {
            jwk["kid"]: jwk
            for jwk in response.json()["keys"]
            if jwk.get("use", "sig") == "sig"
        }
        self._fetched_at = time.monotonic()
        # Shows when the server picks up a new key of the issuer.
        logger.debug("jwks_fetched", kids=sorted(self._keys))

    async def get(self, kid: str | None) -> dict:
        if not self._keys or (kid and kid not in self._keys):
            await self._fetch()
        if kid is None and len(self._keys) == 1:  # токен без kid, ключ один
            return next(iter(self._keys.values()))
        return (
            self._keys.get(kid, {}) if kid else {}
        )  # {} → подпись не проверить → 401


class JwtVerifier(TokenVerifier):
    """TokenVerifier для MCP-сервера: aud и iss — только свои.

    Возвращает AccessToken, в котором claims токена доезжают до кода
    инструмента (get_access_token()) — субъект читается из проверенного
    токена вызова, а не из аргументов.
    """

    def __init__(self, resource: str) -> None:
        self.resource = resource
        self.jwks = JwkCache(f"{ISSUER_URL}/jwks.json")

    async def verify_bearer(self, token: str) -> dict | None:
        """Проверка одного Bearer-токена → claims или None.

        Четыре проверки: подпись по ключу из JWKS, издатель, адресат, срок.
        Любая не сошлась — None (SDK ответит 401 с resource_metadata).
        """
        try:
            header = jwt.get_unverified_header(token)
            key = await self.jwks.get(header.get("kid"))
            if not key:
                logger.warning(
                    "token_rejected",
                    reason="unknown_kid",
                    kid=header.get("kid"),
                )
                return None
            public_key = RSAAlgorithm.from_jwk(key)
            if not isinstance(
                public_key, RSAPublicKey
            ):  # JWKS publishes public keys only
                logger.warning("token_rejected", reason="not_rsa_key")
                return None
            claims = jwt.decode(
                token,
                key=public_key,
                algorithms=["RS256"],
                audience=self.resource,
                issuer=ISSUER_URL,
            )
        except (jwt.PyJWTError, httpx2.HTTPError) as error:
            # кривой токен или недоступна публикация ключей — вызов не обслуживается
            logger.warning("token_rejected", reason=type(error).__name__)
            return None
        logger.debug(
            "token_accepted", sub=claims.get("sub"), aud=claims.get("aud")
        )
        return claims

    async def verify_token(self, token: str) -> AccessToken | None:
        claims = await self.verify_bearer(token)
        if claims is None:
            return None
        return AccessToken(
            token=token,
            client_id="demo-backend",
            scopes=claims.get("scope", "").split(),
            expires_at=claims.get("exp"),
            resource=claims.get("aud"),
            subject=claims.get("sub"),
            claims=claims,
        )


def make_mcp_server(name: str, *, resource: str, instructions: str = ""):
    """MCPServer с включённой авторизацией: resource server по спецификации.

    SDK по этим настройкам сам ставит middleware: проверка Bearer в каждом
    запросе, привязка токена к адресату (validate_token_resource), 401 с
    WWW-Authenticate resource_metadata, метаданные защищённого ресурса
    (RFC 9728).
    """
    from mcp.server import MCPServer
    from mcp.server.auth.settings import AuthSettings
    from pydantic import AnyHttpUrl

    server = MCPServer(
        name=name,
        instructions=instructions or None,
        auth=AuthSettings(
            issuer_url=AnyHttpUrl(ISSUER_URL),
            resource_server_url=AnyHttpUrl(resource),
            validate_token_resource=True,
        ),
        token_verifier=JwtVerifier(resource),
    )
    return server


def build_root_metadata_routes(server: MCPServer) -> list[Route]:
    """Return routes that serve a server's resource metadata at the host root.

    The 401 answer's `resource_metadata` link puts the metadata at
    /.well-known/oauth-protected-resource/<path>, at the root of the host, as
    RFC 9728 asks for a resource with a path. The SDK serves it inside the MCP
    app, so when the app is mounted under /<path> the metadata ends up at
    /<path>/.well-known/... and the link answers 404. These routes serve the
    same metadata where the link points.
    """
    auth = server.settings.auth
    # A server without auth has no metadata to serve.
    if auth is None or auth.resource_server_url is None:
        return []
    return create_protected_resource_routes(
        resource_url=auth.resource_server_url,
        authorization_servers=[auth.issuer_url],
        scopes_supported=auth.required_scopes,
    )
