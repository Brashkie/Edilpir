!> Patrón de medida del cielo. Hace las mismas cuentas que `crates/kernels/native/sky.zig`
!> pero en doble precisión, con muchos más pasos y sin tablas donde el error importa.
!> Está escrito aparte para que un fallo en uno no se repita en el otro.
!>
!>   cielo ALTURA BRUMA
!>
!> Escribe el color de una de cada tres filas y columnas, y al final el del sol.
!> Lo compila y lo compara `edilpir-stress cielo`.
module atmosfera
   implicit none
   private
   public :: dp, transmitida, cielo, rebotes, preparar, SUELO, OJO

   integer, parameter :: dp = kind(1.0d0)
   real(dp), parameter :: PI = acos(-1.0_dp)
   !> Kilómetros: radio de la Tierra, final de la atmósfera y altura de la vista.
   real(dp), parameter :: SUELO = 6360, TOPE = 6460, OJO = 0.2_dp
   !> Por kilómetro, a nivel del mar.
   real(dp), parameter :: RAYLEIGH(3) = [5.802e-3_dp, 13.558e-3_dp, 33.1e-3_dp]
   real(dp), parameter :: MIE = 3.996e-3_dp, MIE_ABSORBIDA = 4.4e-4_dp
   real(dp), parameter :: OZONO(3) = [0.65e-3_dp, 1.881e-3_dp, 0.085e-3_dp]
   real(dp), parameter :: ALBEDO = 0.3_dp, ADELANTE = 0.8_dp

   real(dp) :: bruma = 1

   !> Tabla fina de los rebotes. El coseno del sol va con la raíz, para que haya detalle en
   !> el ocaso, y la altura también.
   integer, parameter :: SOLES = 97, ALTURAS = 33
   real(dp) :: rebote(3, SOLES, ALTURAS) = 0

contains

   subroutine preparar(cuanta)
      real(dp), intent(in) :: cuanta
      bruma = min(max(cuanta, 0.0_dp), 20.0_dp)
   end subroutine preparar

   !> Lo que dispersan el aire y las partículas a una altura, y lo que se pierde.
   pure subroutine medio(altura, aire, polvo, perdida)
      real(dp), intent(in) :: altura
      real(dp), intent(out) :: aire(3), polvo, perdida(3)
      real(dp) :: h, motas
      h = max(altura, 0.0_dp)
      motas = exp(-h/1.2_dp)*bruma
      aire = RAYLEIGH*exp(-h/8)
      polvo = MIE*motas
      perdida = aire + polvo + MIE_ABSORBIDA*motas + OZONO*max(1 - abs(h - 25)/15, 0.0_dp)
   end subroutine medio

   !> Hasta dónde llega un rayo, y si acaba en el suelo.
   pure subroutine alcance(radio, sube, largo, choca)
      real(dp), intent(in) :: radio, sube
      real(dp), intent(out) :: largo
      logical, intent(out) :: choca
      real(dp) :: medio_b, dentro
      medio_b = radio*sube
      dentro = medio_b**2 - radio**2 + SUELO**2
      choca = sube < 0 .and. dentro >= 0
      if (choca) then
         largo = -medio_b - sqrt(dentro)
      else
         largo = -medio_b + sqrt(max(medio_b**2 - radio**2 + TOPE**2, 0.0_dp))
      end if
   end subroutine alcance

   !> Parte de la luz del sol que llega a un punto, por la regla de Simpson.
   pure function transmitida(radio, sol, pasos) result(parte)
      real(dp), intent(in) :: radio, sol
      integer, intent(in) :: pasos
      real(dp) :: parte(3), largo, s, t, r, aire(3), polvo, perdida(3), suma(3), peso
      logical :: choca
      integer :: i
      call alcance(radio, sol, largo, choca)
      parte = 0
      if (choca) return
      suma = 0
      do i = 0, 2*pasos
         ! Con t = largo·s², los pasos son cortos donde el aire es más denso.
         s = real(i, dp)/(2*pasos)
         t = largo*s**2
         r = sqrt(radio**2 + t**2 + 2*radio*t*sol)
         call medio(r - SUELO, aire, polvo, perdida)
         peso = merge(1.0_dp, merge(4.0_dp, 2.0_dp, mod(i, 2) == 1), i == 0 .or. i == 2*pasos)
         suma = suma + peso*perdida*2*largo*s
      end do
      parte = exp(-suma/(6*pasos))
   end function transmitida

   pure function rebotada(altura, sol) result(luz)
      real(dp), intent(in) :: altura, sol
      real(dp) :: luz(3), x, y
      integer :: i, j
      x = (1 + sign(sqrt(min(abs(sol), 1.0_dp)), sol))/2*(SOLES - 1)
      y = sqrt(min(max(altura, 0.0_dp)/(TOPE - SUELO), 1.0_dp))*(ALTURAS - 1)
      i = min(int(x), SOLES - 2)
      j = min(int(y), ALTURAS - 2)
      x = x - i
      y = y - j
      luz = (rebote(:, i + 1, j + 1)*(1 - x) + rebote(:, i + 2, j + 1)*x)*(1 - y) &
            + (rebote(:, i + 1, j + 2)*(1 - x) + rebote(:, i + 2, j + 2)*x)*y
   end function rebotada

   !> Luz que llega por un rayo. `ambas` es el coseno entre el rayo y el sol. Al calcular
   !> los rebotes se supone que se dispersa por igual en todas direcciones, y `otra` es
   !> la parte que volvería a dispersarse.
   pure subroutine recoger(radio, sube, sol, ambas, pasos, finos, uniforme, luz, otra)
      real(dp), intent(in) :: radio, sube, sol, ambas
      integer, intent(in) :: pasos, finos
      logical, intent(in) :: uniforme
      real(dp), intent(out) :: luz(3), otra(3)
      real(dp) :: largo, queda(3), t, paso, a, b, r, altura, coseno, aire(3), polvo, perdida(3)
      real(dp) :: fase_aire, fase_polvo, directa(3), origen(3), guarda(3), parte(3)
      logical :: choca
      integer :: i
      call alcance(radio, sube, largo, choca)
      fase_aire = 1/(4*PI)
      fase_polvo = fase_aire
      if (.not. uniforme) then
         fase_aire = 3/(16*PI)*(1 + ambas**2)
         fase_polvo = (1 - ADELANTE**2)/(1 + ADELANTE**2 - 2*ADELANTE*ambas)**1.5_dp/(4*PI)
      end if
      luz = 0
      otra = 0
      queda = 1
      do i = 1, pasos
         a = real(i - 1, dp)/pasos
         b = real(i, dp)/pasos
         t = (a**2 + b**2)/2*largo
         paso = (b**2 - a**2)*largo
         r = sqrt(radio**2 + t**2 + 2*radio*t*sube)
         altura = r - SUELO
         coseno = (radio*sol + t*ambas)/r
         call medio(altura, aire, polvo, perdida)
         directa = transmitida(r, coseno, finos)
         origen = directa*(aire*fase_aire + polvo*fase_polvo)
         if (.not. uniforme) origen = origen + (aire + polvo)*rebotada(altura, coseno)
         guarda = exp(-perdida*paso)
         parte = queda*(1 - guarda)/max(perdida, 1e-12_dp)
         luz = luz + origen*parte
         otra = otra + (aire + polvo)*parte
         queda = queda*guarda
      end do
      if (choca) then
         r = sqrt(radio**2 + largo**2 + 2*radio*largo*sube)
         coseno = (radio*sol + largo*ambas)/r
         luz = luz + queda*transmitida(max(r, SUELO), coseno, finos)*max(coseno, 0.0_dp)*ALBEDO/PI
      end if
   end subroutine recoger

   !> Suma de todos los rebotes a partir del segundo, en toda la tabla.
   subroutine rebotes()
      integer, parameter :: FILAS = 12, VUELTAS = 8
      integer :: i, j, k, l
      real(dp) :: radio, sol, sube, ambas, luz(3), otra(3), suma(3), vuelve(3)
      !$omp parallel do private(i, j, k, l, radio, sol, sube, ambas, luz, otra, suma, vuelve) schedule(dynamic)
      do j = 1, ALTURAS
         radio = SUELO + max((real(j - 1, dp)/(ALTURAS - 1))**2*(TOPE - SUELO), 0.01_dp)
         do i = 1, SOLES
            sol = 2*real(i - 1, dp)/(SOLES - 1) - 1
            sol = sign(sol**2, sol)
            suma = 0
            vuelve = 0
            do k = 1, FILAS
               sube = (2*k - 1)/real(FILAS, dp) - 1
               do l = 1, VUELTAS
                  ambas = sube*sol + sqrt((1 - sube**2)*(1 - sol**2))*cos(PI*(l - 0.5_dp)/VUELTAS)
                  call recoger(radio, sube, sol, ambas, 64, 12, .true., luz, otra)
                  suma = suma + luz/(FILAS*VUELTAS)
                  vuelve = vuelve + otra/(FILAS*VUELTAS)
               end do
            end do
            rebote(:, i, j) = suma/(1 - min(vuelve, 0.99_dp))
         end do
      end do
   end subroutine rebotes

   !> El color de un punto del cielo. `medio_giro` y `alto` van de 0 a 1, como en la tabla
   !> que usa el programa.
   pure function cielo(altura_sol, medio_giro, alto) result(luz)
      real(dp), intent(in) :: altura_sol, medio_giro, alto
      real(dp) :: luz(3), otra(3), sube, ambas
      sube = alto**2
      ambas = sube*sin(altura_sol) + sqrt(max(1 - sube**2, 0.0_dp))*cos(altura_sol)*(1 - 2*medio_giro**2)
      call recoger(SUELO + OJO, sube, sin(altura_sol), ambas, 400, 40, .false., luz, otra)
   end function cielo
end module atmosfera

program principal
   use atmosfera
   implicit none
   integer, parameter :: LADO = 64, SALTO = 3
   character(len=64) :: texto
   real(dp) :: altura, cuanta
   real(dp) :: colores(3, 0:(LADO - 1)/SALTO, 0:(LADO - 1)/SALTO)
   integer :: x, y, fallo
   if (command_argument_count() /= 2) error stop 'uso: cielo ALTURA BRUMA'
   call get_command_argument(1, texto)
   read (texto, *, iostat=fallo) altura
   if (fallo /= 0) error stop 'la altura no es un número'
   call get_command_argument(2, texto)
   read (texto, *, iostat=fallo) cuanta
   if (fallo /= 0) error stop 'la bruma no es un número'
   altura = min(max(altura, -0.1_dp), acos(0.0_dp))
   call preparar(cuanta)
   call rebotes()
   !$omp parallel do collapse(2) schedule(dynamic)
   do y = 0, ubound(colores, 3)
      do x = 0, ubound(colores, 2)
         colores(:, x, y) = cielo(altura, real(SALTO*x, dp)/(LADO - 1), real(SALTO*y, dp)/(LADO - 1))
      end do
   end do
   print '(3(es16.8))', colores
   print '(3(es16.8))', transmitida(SUELO + OJO, sin(altura), 2000)
end program principal
