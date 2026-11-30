import { useQuery } from '@tanstack/react-query';
import { ArrowLeft } from 'lucide-react';
import { Link, useNavigate } from 'react-router-dom';
import { BrandLogo } from '@/components/ui/BrandLogo';
import { Skeleton } from '@/components/ui';
import { authService } from '@/services';

export type LegalDocument = 'terms' | 'privacy';

const DOCUMENTS: Record<LegalDocument, { title: string; path: string }> = {
  terms: { title: 'Conditions d’utilisation', path: '/conditions' },
  privacy: { title: 'Politique de confidentialité', path: '/confidentialite' },
};

/**
 * Page publique (sans connexion) d'un des textes légaux, à l'adresse /conditions ou
 * /confidentialite : on peut en partager le lien. Le texte est celui en vigueur, rédigé
 * par le super admin dans les paramètres de la plateforme.
 */
export function LegalPage({ document }: { document: LegalDocument }) {
  const navigate = useNavigate();
  const terms = useQuery({ queryKey: ['legal-terms'], queryFn: () => authService.legalTerms() });
  const { title } = DOCUMENTS[document];
  const other: LegalDocument = document === 'terms' ? 'privacy' : 'terms';
  const text = document === 'terms' ? terms.data?.termsText : terms.data?.privacyText;

  // Arrivé par un lien partagé : pas de page précédente dans l'application.
  const back = () => (window.history.length > 1 ? navigate(-1) : navigate('/'));

  return (
    <main className="min-h-[100dvh] bg-auth-page px-4 py-6 font-jakarta text-auth-ink sm:py-10">
      <div className="mx-auto w-full max-w-[720px]">
        <div className="mb-5 flex items-center justify-between gap-3">
          <button
            type="button"
            onClick={back}
            className="inline-flex min-h-[44px] items-center gap-2 font-semibold text-auth-primary hover:text-auth-primary-hover"
          >
            <ArrowLeft className="h-5 w-5" aria-hidden="true" />
            Retour
          </button>
          <Link to="/">
            <BrandLogo className="max-w-[130px]" />
          </Link>
        </div>
        <article className="rounded-[16px] bg-white px-5 py-7 shadow-[0_1px_2px_rgba(19,35,58,0.06)] sm:px-8">
          <h1 className="text-[24px] font-bold leading-8">{title}</h1>
          {terms.data ? (
            <p className="mt-1 text-[14px] text-auth-muted">Version {terms.data.version}</p>
          ) : null}
          <div className="mt-6">
            {terms.isError ? (
              <p role="alert" className="text-[15px] text-auth-error">
                Impossible de charger ce texte. Vérifiez la connexion puis réessayez.
              </p>
            ) : terms.data ? (
              <p className="whitespace-pre-line text-[15px] leading-6">{text}</p>
            ) : (
              <div className="flex flex-col gap-3">
                <Skeleton className="h-4 w-full" />
                <Skeleton className="h-4 w-11/12" />
                <Skeleton className="h-4 w-4/5" />
              </div>
            )}
          </div>
        </article>
        <p className="mt-5 text-center text-[14px]">
          <Link
            to={DOCUMENTS[other].path}
            className="font-semibold text-auth-primary underline underline-offset-2 hover:text-auth-primary-hover"
          >
            {DOCUMENTS[other].title}
          </Link>
        </p>
      </div>
    </main>
  );
}

export function TermsPage() {
  return <LegalPage document="terms" />;
}

export function PrivacyPage() {
  return <LegalPage document="privacy" />;
}
