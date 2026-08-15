// ABOUTME: Route table and the provider stack the whole app runs inside.
// ABOUTME: Reference data loads once, behind the auth gate, and is shared from there.

import { Navigate, Route, Routes } from 'react-router-dom'
import { AuthProvider } from './AuthProvider'
import { StatusesProvider } from './StatusesProvider'
import { ThemeProvider } from './ThemeProvider'
import { RequireAuth } from './RequireAuth'
import { AppShell } from './AppShell'
import { SignIn } from '../routes/SignIn/SignIn'
import { ClinicsList } from '../routes/ClinicsList/ClinicsList'
import { ClinicDetail } from '../routes/ClinicDetail/ClinicDetail'
import { ClinicEdit } from '../routes/ClinicEdit/ClinicEdit'
import { ClinicNew } from '../routes/ClinicNew/ClinicNew'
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
            <Route path="/clinics" element={<ClinicsList />} />
            <Route path="/clinics/new" element={<ClinicNew />} />
            <Route path="/clinics/:id" element={<ClinicDetail />} />
            <Route path="/clinics/:id/edit" element={<ClinicEdit />} />
            <Route path="*" element={<NotFound />} />
          </Route>
        </Routes>
      </AuthProvider>
    </ThemeProvider>
  )
}
