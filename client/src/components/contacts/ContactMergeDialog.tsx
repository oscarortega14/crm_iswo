import { useEffect, useState } from 'react'
import { useMutation, useQueries, useQueryClient } from '@tanstack/react-query'
import { toast } from 'sonner'
import { Loader2, Merge } from 'lucide-react'
import { Button } from '@/components/ui/button'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
import {
  fetchContactDetail,
  getCompanyLabel,
  mergeContacts,
  type ContactSummary,
} from '@/lib/contactApi'
import { formatRailsError } from '@/lib/api'
import { invalidateContactsQueries, queryKeys } from '@/lib/queryClient'
import { cn } from '@/lib/utils'

/** Igual que el backend (ContactsController::MERGE_LIMIT). */
export const CONTACT_MERGE_LIMIT = 20

interface ContactMergeDialogProps {
  open: boolean
  onOpenChange: (open: boolean) => void
  contactIds: string[]
  onMerged: (survivor: ContactSummary) => void
}

const shown = (v?: string) => (v && v !== '-' ? v : null)

/**
 * Fusionar contactos seleccionados en /contacts (admin/manager): se elige cuál
 * queda como principal y los demás le pasan todo. Lo que choca con un dato
 * distinto del principal (otro correo, celular…) se guarda en su ficha en
 * «Otros datos (de contactos fusionados)».
 */
export function ContactMergeDialog({ open, onOpenChange, contactIds, onMerged }: ContactMergeDialogProps) {
  const queryClient = useQueryClient()
  const [survivorId, setSurvivorId] = useState<string | null>(null)

  // Detalle de cada seleccionado (pueden venir de páginas distintas de la lista).
  const results = useQueries({
    queries: contactIds.map((id) => ({
      queryKey: queryKeys.contacts.detail(id),
      queryFn: () => fetchContactDetail(id),
      enabled: open,
      staleTime: 30_000,
    })),
  })
  const loading = results.some((r) => r.isLoading)
  const failed = results.some((r) => r.isError)
  const contacts = results.map((r) => r.data).filter((c): c is ContactSummary => Boolean(c))

  // Por defecto, el que tiene más oportunidades (a igualdad, el primero).
  useEffect(() => {
    if (!open) {
      setSurvivorId(null)
      return
    }
    if (survivorId && contacts.some((c) => c.id === survivorId)) return
    if (contacts.length !== contactIds.length) return
    const best = contacts.reduce<ContactSummary | null>(
      (acc, c) => (!acc || c.opportunitiesCount > acc.opportunitiesCount ? c : acc),
      null,
    )
    if (best) setSurvivorId(best.id)
  }, [open, contacts, contactIds.length, survivorId])
  // (contacts cambia de referencia en cada render; el efecto solo asigna si
  // todavía no hay un principal válido, así que no entra en bucle.)

  const survivor = contacts.find((c) => c.id === survivorId)
  const others = contactIds.length - 1

  const mutation = useMutation({
    mutationFn: () => mergeContacts(survivorId!, contactIds),
    onSuccess: async (merged) => {
      toast.success(`${others} contacto(s) fusionado(s) en «${merged.fullName}»`)
      contactIds.forEach((id) => queryClient.removeQueries({ queryKey: queryKeys.contacts.detail(id) }))
      await invalidateContactsQueries(queryClient)
      void queryClient.invalidateQueries({ queryKey: queryKeys.opportunities.all })
      onMerged(merged)
    },
    onError: (err: unknown) => {
      toast.error(formatRailsError(err, 'No se pudieron fusionar los contactos'))
    },
  })

  const tooMany = contactIds.length > CONTACT_MERGE_LIMIT

  return (
    <Dialog open={open} onOpenChange={(o) => !mutation.isPending && onOpenChange(o)}>
      <DialogContent className="max-h-[90vh] overflow-y-auto sm:max-w-xl">
        <DialogHeader>
          <DialogTitle className="flex items-center gap-2">
            <Merge className="size-4" />
            Fusionar {contactIds.length} contactos
          </DialogTitle>
          <DialogDescription>
            Elige cuál queda como contacto principal. Los demás le pasan sus oportunidades, conversaciones
            de WhatsApp, citas, campañas, notas y orígenes, y quedan archivados.
          </DialogDescription>
        </DialogHeader>

        {tooMany ? (
          <p className="text-sm text-destructive">
            Se pueden fusionar hasta {CONTACT_MERGE_LIMIT} contactos a la vez.
          </p>
        ) : loading ? (
          <div className="flex items-center gap-2 py-6 text-sm text-muted-foreground">
            <Loader2 className="size-4 animate-spin" /> Cargando contactos…
          </div>
        ) : failed ? (
          <p className="text-sm text-destructive">
            No se pudo cargar alguno de los contactos (quizá ya fue eliminado o fusionado).
          </p>
        ) : (
          <div role="radiogroup" aria-label="Contacto principal" className="space-y-2">
            {contacts.map((c) => {
              const checked = c.id === survivorId
              const company = getCompanyLabel(c.company)
              const details = [shown(c.email), shown(c.phone), c.documentId, company !== '-' ? company : null]
                .filter(Boolean)
                .join(' · ')
              return (
                <label
                  key={c.id}
                  className={cn(
                    'flex cursor-pointer items-start gap-3 rounded-lg border p-3 transition-colors',
                    checked ? 'border-primary bg-primary/5' : 'hover:bg-muted/50',
                  )}
                >
                  <input
                    type="radio"
                    name="merge-survivor"
                    className="mt-1 accent-[hsl(var(--primary))]"
                    checked={checked}
                    onChange={() => setSurvivorId(c.id)}
                  />
                  <div className="min-w-0 flex-1">
                    <p className="flex flex-wrap items-center gap-2 text-sm font-medium">
                      {c.fullName}
                      {checked && (
                        <span className="rounded-full bg-primary px-2 py-0.5 text-[11px] font-medium text-primary-foreground">
                          Principal
                        </span>
                      )}
                    </p>
                    <p className="truncate text-xs text-muted-foreground">{details || 'Sin datos de contacto'}</p>
                    <p className="text-xs text-muted-foreground">
                      {c.opportunitiesCount} oportunidad(es)
                      {c.ownerName && ` · ${c.ownerName}`}
                    </p>
                  </div>
                </label>
              )
            })}
          </div>
        )}

        {survivor && !tooMany && !loading && !failed && (
          <ul className="list-disc space-y-1 rounded-lg bg-muted/40 py-3 pl-8 pr-3 text-xs text-muted-foreground">
            <li>«{survivor.fullName}» conserva sus datos; los vacíos se completan con los de los demás.</li>
            <li>
              Si otro tiene un dato distinto (otro correo, celular, cédula, empresa…), no se pierde: queda en
              la ficha en «Otros datos (de contactos fusionados)».
            </li>
            <li>Se respetan las bajas de WhatsApp y de correo de cualquiera de ellos.</li>
            <li>No se puede deshacer desde el CRM; queda registrado en Auditoría.</li>
          </ul>
        )}

        <DialogFooter>
          <Button variant="outline" onClick={() => onOpenChange(false)} disabled={mutation.isPending}>
            Cancelar
          </Button>
          <Button
            onClick={() => mutation.mutate()}
            disabled={!survivor || tooMany || loading || failed || mutation.isPending}
            className="gap-1.5"
          >
            {mutation.isPending ? <Loader2 className="size-4 animate-spin" /> : <Merge className="size-4" />}
            {survivor ? `Fusionar en «${survivor.fullName}»` : 'Fusionar'}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  )
}
