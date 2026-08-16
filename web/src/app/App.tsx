// ABOUTME: Route table and the provider stack the whole app runs inside.
// ABOUTME: Reference data loads once, behind the auth gate, and is shared from there.

import { Navigate, Outlet, Route, Routes } from 'react-router-dom'
import { AuthProvider } from './AuthProvider'
import { OrgUnitTypesProvider } from './OrgUnitTypesProvider'
import { StatusesProvider } from './StatusesProvider'
import { ThemeProvider } from './ThemeProvider'
import { RequireAuth } from './RequireAuth'
import { AppShell } from './AppShell'
import { SignIn } from '../routes/SignIn/SignIn'
import { ClinicsList } from '../routes/ClinicsList/ClinicsList'
import { ClinicDetail } from '../routes/ClinicDetail/ClinicDetail'
import { ClinicEdit } from '../routes/ClinicEdit/ClinicEdit'
import { ClinicNew } from '../routes/ClinicNew/ClinicNew'
import { Organization } from '../routes/Organization/Organization'
import { OrgUnitDetail } from '../routes/OrgUnitDetail/OrgUnitDetail'
import { OrgUnitNew } from '../routes/OrgUnitNew/OrgUnitNew'
import { OrgUnitRename } from '../routes/OrgUnitRename/OrgUnitRename'
import { NotFound } from '../routes/NotFound/NotFound'

export function App() {
  return (
    <ThemeProvider>
      <AuthProvider>
        <Routes>
          <Route path="/sign-in" element={<SignIn />} />

          <Route
            element={
              <RequireAuth>
                <StatusesProvider>
                  <AppShell />
                </StatusesProvider>
              </RequireAuth>
            }
          >
            <Route path="/" element={<Navigate to="/clinics" replace />} />
            <Route path="/clinics/new" element={<ClinicNew />} />
            <Route path="/clinics/:id/edit" element={<ClinicEdit />} />

            {/* The level reference data is loaded here rather than at the top,
                because only these screens read it: the organization screens
                render the ladder, and the clinic screens have to know which
                levels can hold a clinic before offering one as a destination.
                The provider stays mounted while moving between them, so it is
                fetched once per visit rather than once per page. The two forms
                above sit outside it because neither reads a level. */}
            <Route
              element={
                <OrgUnitTypesProvider>
                  <Outlet />
                </OrgUnitTypesProvider>
              }
            >
              <Route path="/clinics" element={<ClinicsList />} />
              <Route path="/clinics/:id" element={<ClinicDetail />} />
              <Route path="/organization" element={<Organization />} />
              <Route path="/organization/new" element={<OrgUnitNew />} />
              <Route path="/organization/:id" element={<OrgUnitDetail />} />
              <Route path="/organization/:id/rename" element={<OrgUnitRename />} />
            </Route>

            <Route path="*" element={<NotFound />} />
          </Route>
        </Routes>
      </AuthProvider>
    </ThemeProvider>
  )
}
