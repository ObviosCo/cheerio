// Configuration fragment for oidc-provider 9.16.3. See README.md before use.
// Pass a trusted directory lookup for teamFor. Enforce membership at login,
// consent and refresh too. Merge with your provider's production settings.
// Replace assistant-demo and its callback with your actual assistant client.
import { errors } from 'oidc-provider';

export function cheerio(origin, teamFor) {
  const api = origin + '/cheerio/api';
  const mcp = origin + '/cheerio/mcp';
  return {
    clients: [
      { client_id: 'cheerio-mac', application_type: 'native',
        redirect_uris: ['co.obvios.cheerio:/oauth/callback'],
        token_endpoint_auth_method: 'none', response_types: ['code'],
        grant_types: ['authorization_code', 'refresh_token'] },
      { client_id: 'assistant-demo', application_type: 'native',
        redirect_uris: ['http://127.0.0.1:49155/callback'],
        token_endpoint_auth_method: 'none', response_types: ['code'],
        grant_types: ['authorization_code'] }
    ],
    pkce: { required: () => true },
    features: {
      resourceIndicators: {
        enabled: true,
        getResourceServerInfo(ctx, resource, client) {
          let scope;
          if (resource === api && client.clientId === 'cheerio-mac') scope = 'cheerio:sync';
          else if (resource === mcp && client.clientId === 'assistant-demo') scope = 'cheerio:mcp';
          else throw new errors.InvalidTarget();
          return { audience: resource, scope, accessTokenFormat: 'jwt',
            jwt: { sign: { alg: 'RS256' } } };
        }
      }
    },
    async extraTokenClaims(ctx, token) {
      if (![api, mcp].includes(token.aud)) return {};
      const team = await teamFor(token.accountId);
      if (!team) throw new errors.InvalidGrant();
      return { team };
    }
  };
}
