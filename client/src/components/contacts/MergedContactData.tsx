import { useQuery } from '@tanstack/react-query'
import { Merge } from 'lucide-react'
import { fetchFieldDefinitions } from '@/lib/fieldDefinitions'
import { getAuthQueryScope } from '@/lib/queryClient'
import { formatRelativeTime } from '@/lib/utils'
import type { MergedContactEntry } from '@/lib/contactApi'

/** Nombre visible de cada dato guardado en `fields` (ver Contacts::Merger). */
export const MERGED_FIELD_LABELS: Record<string, string> = {
  name: 'Nombre',
  email: 'Correo',
  phone: 'Celular',
  document_id: 'Cédula / NIT',
  company: 'Empresa',
  job_title: 'Cargo',
  city: 'Ciudad',
  country: 'País',
  owner: 'Asesor',
}

/**
 * Lo que trajeron contactos fusionados en este y no cabía porque ya tenía otro
 * valor: otro correo, otro celular, otro documento, campos personalizados…
 */
export function MergedContactData({ entries }: { entries: MergedContactEntry[] }) {
  const hasCustom = entries.some((e) => Object.keys(e.custom_fields ?? {}).length > 0)
  const { data: defs = [] } = useQuery({
    queryKey: ['tenant_field_definitions', 'contact', getAuthQueryScope()],
    queryFn: () => fetchFieldDefinitions('contact'),
    staleTime: 5 * 60 * 1000,
    enabled: hasCustom,
  })
  const customLabel = (key: string) => defs.find((d) => d.key === key)?.label || key.replace(/_/g, ' ')

  if (!entries.length) return null

  return (
    <div className="flex items-start gap-3">
      <div className="mt-0.5 flex h-8 w-8 shrink-0 items-center justify-center rounded-md bg-muted">
        <Merge className="h-4 w-4 text-muted-foreground" />
      </div>
      <div className="min-w-0 flex-1 space-y-2">
        <p className="text-xs text-muted-foreground">Otros datos (de contactos fusionados)</p>
        {entries.map((entry, i) => {
          const rows: [string, string][] = [
            ...Object.entries(entry.fields ?? {}).map(
              ([k, v]) => [MERGED_FIELD_LABELS[k] ?? k, String(v)] as [string, string],
            ),
            ...Object.entries(entry.custom_fields ?? {}).map(
              ([k, v]) => [customLabel(k), String(v)] as [string, string],
            ),
          ]
          return (
            <div key={`${entry.contact_id}-${i}`} className="rounded-md border bg-muted/30 px-3 py-2">
              <p className="text-xs text-muted-foreground">
                De «{entry.name || 'Contacto'}»
                {entry.merged_at && ` · ${formatRelativeTime(entry.merged_at)}`}
                {entry.merged_by && ` · por ${entry.merged_by}`}
              </p>
              <dl className="mt-1 grid grid-cols-[auto_minmax(0,1fr)] gap-x-3 gap-y-0.5 text-sm">
                {rows.map(([label, value]) => (
                  <div key={label} className="contents">
                    <dt className="text-muted-foreground">{label}</dt>
                    <dd className="break-words">{value}</dd>
                  </div>
                ))}
              </dl>
            </div>
          )
        })}
      </div>
    </div>
  )
}
