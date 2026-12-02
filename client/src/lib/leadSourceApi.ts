import api from '@/lib/api'
import { jsonApiPrimaryList } from '@/lib/opportunityApi'
import { getAuthQueryScope } from '@/lib/queryClient'
import type { LeadSource } from '@/types'

/** Clave compartida de las fuentes activas del tenant (alta rápida, exportar, ficha del lead). */
export const activeLeadSourcesQueryKey = () => ['leadSources', 'active', getAuthQueryScope()] as const

/** GET /lead_sources?active=true — fuentes que se pueden asignar a un lead. */
export async function fetchActiveLeadSources(): Promise<LeadSource[]> {
  const res = await api.get('/lead_sources', { params: { active: true } })
  return jsonApiPrimaryList(res.data).map((r) => ({
    id: String(r.id),
    name: String(r.attributes?.name ?? ''),
    kind: String(r.attributes?.kind ?? 'manual') as LeadSource['kind'],
    active: Boolean(r.attributes?.active ?? true),
    opportunities_count: Number(r.attributes?.opportunities_count ?? 0),
    created_at: String(r.attributes?.created_at ?? ''),
  }))
}
