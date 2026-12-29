!> Lo que comparten las tablas de los metales rugosos y del cristal esmerilado: una
!> superficie hecha de microfacetas (GGX) que se tapan unas a otras (Smith).
module microfacetas
   implicit none
   integer, parameter :: dp = kind(1.0d0)
   real(dp), parameter :: PI = acos(-1.0_dp)

   !> Las microfacetas que se ven desde un ángulo.
   type :: vista
      real(dp) :: coseno, seno, alfa, sombra, v(3), mezcla
   end type vista

contains

   !> Coseno de la columna `i`. Va al cuadrado: al ras es donde más cambia.
   pure function coseno_de(i, lado) result(coseno)
      integer, intent(in) :: i, lado
      real(dp) :: coseno
      coseno = max((real(i - 1, dp)/(lado - 1))**2, 1e-4_dp)
   end function coseno_de

   !> Rugosidad, ya al cuadrado, de la fila `j`.
   pure function alfa_de(j, lado) result(alfa)
      integer, intent(in) :: j, lado
      real(dp) :: alfa
      alfa = max(real(j - 1, dp)/(lado - 1), 0.02_dp)**2
   end function alfa_de

   pure function mirar(coseno, alfa) result(m)
      real(dp), intent(in) :: coseno, alfa
      type(vista) :: m
      m%coseno = coseno
      m%alfa = alfa
      m%seno = sqrt(max(1 - coseno**2, 0.0_dp))
      m%v = [alfa*m%seno, 0.0_dp, coseno]
      m%v = m%v/norm2(m%v)
      m%mezcla = (1 + m%v(3))/2
      m%sombra = lambda(coseno, alfa)
   end function mirar

   !> Normal de una de las microfacetas visibles (Heitz, 2018): el punto medio de una de
   !> las `pasos**2` partes iguales del disco del que salen.
   pure function normal(m, a, b, pasos) result(h)
      type(vista), intent(in) :: m
      integer, intent(in) :: a, b, pasos
      real(dp) :: h(3), r, giro, x, y, z
      r = sqrt((a - 0.5_dp)/pasos)
      giro = 2*PI*(b - 0.5_dp)/pasos
      ! El primer eje del disco es [0, 1, 0], y el otro, perpendicular a él y a `v`.
      x = r*cos(giro)
      y = (1 - m%mezcla)*sqrt(max(1 - x**2, 0.0_dp)) + m%mezcla*r*sin(giro)
      z = sqrt(max(1 - x**2 - y**2, 0.0_dp))
      h = [m%alfa*(z*m%v(1) - y*m%v(3)), m%alfa*x, max(y*m%v(1) + z*m%v(3), 0.0_dp)]
      h = h/norm2(h)
   end function normal

   pure function lambda(coseno, alfa) result(valor)
      real(dp), intent(in) :: coseno, alfa
      real(dp) :: valor
      valor = (sqrt(1 + alfa**2*max(1 - coseno**2, 0.0_dp)/max(coseno**2, 1e-12_dp)) - 1)/2
   end function lambda
end module microfacetas
